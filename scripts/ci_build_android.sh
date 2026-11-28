#!/usr/bin/env bash
# CI equivalent of build_android.ps1 + build-android-ffi.ps1 + fetch-android-deps.ps1.
# The Windows scripts hard-code a local SDK and Windows NDK clang names, so CI
# uses the Linux NDK toolchain instead. Produces one split APK per ABI.
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
gui="$root/crates/qr_race_gui"
dist="$root/dist/android"
# Tagged CI releases override this with the tag version (v0.1.0 -> 0.1.0).
version="${QR_RACE_VERSION:-$(sed -n 's/^version:[[:space:]]*//p' "$gui/pubspec.yaml" | head -1 | cut -d+ -f1)}"
version="${version#v}"
ort_version="1.29.0"
abis=(arm64-v8a armeabi-v7a x86_64)
declare -A triples=(
    [arm64-v8a]=aarch64-linux-android
    [armeabi-v7a]=armv7-linux-androideabi
    [x86_64]=x86_64-linux-android
)
declare -A clangs=(
    [arm64-v8a]=aarch64-linux-android24-clang
    [armeabi-v7a]=armv7a-linux-androideabi24-clang
    [x86_64]=x86_64-linux-android24-clang
)
declare -A cxxabis=(
    [arm64-v8a]=aarch64-linux-android
    [armeabi-v7a]=arm-linux-androideabi
    [x86_64]=x86_64-linux-android
)

mkdir -p "$dist" "$root/.refs/downloads"

echo "[1/4] Fetching ONNX Runtime $ort_version AAR..."
aar="$root/.refs/downloads/onnxruntime-android-$ort_version.aar"
if [[ ! -s "$aar" ]]; then
    curl -fsSL \
        "https://repo1.maven.org/maven2/com/microsoft/onnxruntime/onnxruntime-android/$ort_version/onnxruntime-android-$ort_version.aar" \
        -o "$aar"
fi
ort_root="$root/.refs/ort-android-$ort_version"
if [[ ! -f "$ort_root/aar/headers/onnxruntime_c_api.h" ]]; then
    rm -rf "$ort_root/aar"
    mkdir -p "$ort_root/aar"
    unzip -oq "$aar" -d "$ort_root/aar"
fi
for abi in "${abis[@]}"; do
    mkdir -p "$ort_root/$abi/include" "$ort_root/$abi/lib"
    cp -f "$ort_root/aar/headers/"* "$ort_root/$abi/include/" 2>/dev/null || true
    cp -f "$ort_root/aar/jni/$abi/libonnxruntime.so" "$ort_root/$abi/lib/"
done

echo "[2/4] Fetching zxing-cpp source for the NDK CMake build..."
zxing="$root/.refs/zxing-cpp-src"
if [[ ! -f "$zxing/CMakeLists.txt" ]]; then
    crate="$root/.refs/downloads/zxing-cpp-0.5.3.crate"
    [[ -s "$crate" ]] || curl -fsSL \
        "https://crates.io/api/v1/crates/zxing-cpp/0.5.3/download" -o "$crate"
    tmp="$root/.refs/downloads/zxing-crate"
    rm -rf "$tmp"
    mkdir -p "$tmp"
    tar -xf "$crate" -C "$tmp"
    rm -rf "$zxing" "$root/.refs/zint"
    mkdir -p "$zxing"
    cp -a "$tmp/zxing-cpp-0.5.3/core/." "$zxing/"
    cp -a "$tmp/zxing-cpp-0.5.3/zint" "$root/.refs/zint"
    # lld only accepts capital -Map on Android.
    sed -i 's/-Wl,-map,/-Wl,-Map=/g' "$zxing/CMakeLists.txt"
fi

sdk="${ANDROID_HOME:-${ANDROID_SDK_ROOT:-}}"
[[ -n "$sdk" && -d "$sdk" ]] || { echo "ANDROID_HOME is not set" >&2; exit 1; }
ndk="${ANDROID_NDK_HOME:-}"
if [[ -z "$ndk" || ! -d "$ndk" ]]; then
    ndk="$(find "$sdk/ndk" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort -V | tail -1)"
fi
[[ -n "$ndk" && -d "$ndk" ]] || { echo "Android NDK not found under $sdk/ndk" >&2; exit 1; }
toolchain="$ndk/toolchains/llvm/prebuilt/linux-x86_64/bin"
echo "  NDK: $ndk"

echo "[3/4] Building Rust FFI for ${abis[*]}..."
for abi in "${abis[@]}"; do
    triple="${triples[$abi]}"
    clang="$toolchain/${clangs[$abi]}"
    llvm_ar="$toolchain/llvm-ar"
    [[ -x "$clang" ]] || { echo "NDK clang missing: $clang" >&2; exit 1; }

    # zxing-cpp is not bundled for Android; it must be built with the NDK
    # toolchain and exposed through ZXING_CPP_LIB_DIR.
    zxing_build="$root/.refs/zxing-android-$abi"
    if [[ ! -f "$zxing_build/libZXing.so" ]]; then
        rm -rf "$zxing_build"
        cmake -S "$zxing" -B "$zxing_build" -G Ninja \
            "-DCMAKE_TOOLCHAIN_FILE=$ndk/build/cmake/android.toolchain.cmake" \
            "-DANDROID_ABI=$abi" -DANDROID_PLATFORM=android-24 \
            -DBUILD_SHARED_LIBS=ON -DZXING_READERS=ON -DZXING_WRITERS=ON \
            -DZXING_WRITERS_OLD=OFF -DZXING_C_API=ON \
            -DZXING_USE_BUNDLED_ZINT=ON -DCMAKE_BUILD_TYPE=Release
        cmake --build "$zxing_build" -j 4
    fi

    env_prefix="${triple//-/_}"
    export ZXING_CPP_LIB_DIR="$zxing_build"
    export "CC_${env_prefix}=$clang"
    export "AR_${env_prefix}=$llvm_ar"
    export "CARGO_TARGET_$(echo "$env_prefix" | tr '[:lower:]' '[:upper:]')_LINKER=$clang"

    cargo build --release --locked --target "$triple" -p qr_race_ffi --no-default-features

    dest="$gui/android/app/src/main/jniLibs/$abi"
    mkdir -p "$dest"
    cp -f "$root/target/$triple/release/libqr_race_ffi.so" "$dest/"
    cp -f "$zxing_build/libZXing.so" "$dest/"
    cp -f "$ort_root/$abi/lib/libonnxruntime.so" "$dest/"
    cxx="$toolchain/../sysroot/usr/lib/${cxxabis[$abi]}/libc++_shared.so"
    [[ -f "$cxx" ]] && cp -f "$cxx" "$dest/" || true
    echo "  packaged $dest"
done

echo "[4/4] Building split APKs with Flutter..."
# The repository uses China mirrors for local builds; GitHub runners reach
# Google Maven / Maven Central directly and the mirrors lag new AGP releases.
sed -i '/maven.aliyun.com/d' "$gui/android/settings.gradle.kts" "$gui/android/build.gradle.kts"
(
    cd "$gui"
    flutter pub get
    flutter build apk --release --split-per-abi
)

apk_dir="$gui/build/app/outputs/flutter-apk"
for abi in "${abis[@]}"; do
    src="$apk_dir/app-$abi-release.apk"
    [[ -f "$src" ]] || { echo "missing split APK: $src" >&2; exit 1; }
    cp -f "$src" "$dist/qr_race-$version-$abi-release.apk"
    echo "  -> $dist/qr_race-$version-$abi-release.apk"
done
echo "Android artifacts: $dist"

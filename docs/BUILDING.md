# Building qr_race

This guide builds the Rust workspace, Android APK, Windows desktop app and web
bundle from a clean checkout. The deployment steps are in
[DEPLOY.md](DEPLOY.md).

## 1. Prerequisites

| Tool | Version used by this repository |
| --- | --- |
| Rust | 1.100 (`rust-version` in `Cargo.toml`); pinned by `Cargo.lock` |
| Flutter | 3.50.x, Dart 3.14.x |
| Android SDK | Platform 36, Build Tools 36.x |
| Android NDK | 28.2.13676358 (the version Flutter 3.50 selects) |
| Gradle | 9.9.1 (Android `gradle-wrapper.properties`) |
| Android Gradle Plugin | 9.5.1 (`android/settings.gradle.kts`) |
| Kotlin Gradle Plugin | 2.4.21 (`android/settings.gradle.kts`) |
| PowerShell | 7.x for the build scripts |
| Python | 3.11+ (release helper scripts) |

The Rust workspace vendors nothing; dependencies are fetched from the configured
registry (`rsproxy-sparse` in this environment). Flutter uses the pinned
`pubspec.lock`.

## 2. Rust dependencies are locked

`Cargo.lock` is committed and is part of the build contract.

```powershell
# Fetch exactly what the lockfile selects; fail if Cargo.lock is stale.
cargo fetch --locked
cargo metadata --locked --no-deps | Out-Null
```

### Updating dependencies

Do this in a dedicated commit:

```powershell
cargo update -v
git diff -- Cargo.lock
```

`cargo update` respects `rust-version = "1.100"` in the workspace manifest. It may
therefore **downgrade** a transitive crate that was previously resolved with a
newer compiler; that is expected and is why the lockfile diff must be reviewed.

After any update, the regression gate is mandatory:

```powershell
pwsh -File scripts\verify.ps1
```

The gate runs:

```text
cargo test --workspace --locked
flutter analyze
flutter test
```

Never ship a release built with a different lockfile than the one tested.

## 3. ONNX Runtime for Rust tests

The detector/SR tests need the ORT 1.29 shared library. The repository keeps it
under `.refs/ort129-root` for local development:

```powershell
$env:ORT_DYLIB_PATH = "D:\Belong\Case\qr_race\.refs\ort129-root\lib\onnxruntime.dll"
cargo test --workspace --locked
```

Without `ORT_DYLIB_PATH`, `ort`'s dynamic loader can pick up an older system
DLL (for example `C:\Windows\System32\onnxruntime.dll`) and tests that load
`models/detect.onnx` / `models/sr.onnx` fail with `Unsupported model IR version`.
The `.refs/ort/win131` copy also works; the repository standardizes on 1.29 for
builds. `scripts/verify.ps1` exports the path automatically.

## 4. Build the Rust workspace

```powershell
cargo build --release --locked
```

Useful binaries:

```text
target\release\qr_race_server.exe
target\release\qr_scan.exe
target\release\qr_bench.exe
```

## 5. Android

### 5.1 Native FFI

The Android app scans in Rust, so the ABI-specific FFI library must be built
before Gradle packages the APK:

```powershell
pwsh -File scripts\build-android-ffi.ps1 -Abi arm64-v8a
```

Repeat for `armeabi-v7a` and `x86_64` when producing all split APKs.
`scripts\build_android.ps1` does this for every ABI.

The local Gradle distribution can be used when the machine has no working
Gradle download. The zip must match the version in
`android/gradle/wrapper/gradle-wrapper.properties` (currently 9.9.1):

```powershell
pwsh -File scripts\build_android.ps1 `
  -GradleDistribution D:\Belong\Case\qr_race\.refs\gradle-9.9.1-bin.zip
```

Artifacts:

```text
dist\android\qr_race-1.0.0-arm64-v8a-release.apk
dist\android\qr_race-1.0.0-armeabi-v7a-release.apk
dist\android\qr_race-1.0.0-x86_64-release.apk
```

### 5.2 Plugin/native mismatch

If a release APK throws `NoSuchMethodError` from a plugin registrar (for example
`SharedPreferencesApiRegistrar.getAll`), the Gradle/Flutter plugin cache is
stale. Rebuild clean:

```powershell
cd crates\qr_race_gui
flutter clean
flutter pub get
cd ..\..
pwsh -File scripts\build_android.ps1
```

Do not ship the APK from before `flutter clean`.

## 6. Windows desktop

```powershell
pwsh -File scripts\build_windows.ps1
```

Output:

```text
dist\windows\qr_race-1.0.0-windows-x64-release.zip
```

The ZIP contains `qr_race_gui.exe`, `qr_race_server.exe`, `qr_race_ffi.dll`,
`onnxruntime.dll` and the Flutter data directory.

## 7. Web (scanner fallback)

```powershell
pwsh -File scripts\build_web.ps1
```

Output:

```text
dist\web\qr_race-1.0.0-web.zip
```

The web build uses the browser camera and the WASM/ZXing fallback; it does not
carry the Android Camera2 zero-copy path.

## 8. Regression gate

`scripts\verify.ps1` is the single command to run before a release:

```powershell
pwsh -File scripts\verify.ps1
```

It sets `ORT_DYLIB_PATH` when the local runtime exists, runs Rust with
`--locked`, then Flutter analyze and test. A dependency update is only accepted
when this passes and the `Cargo.lock` diff is intentional.

## 9. Test layers

| Layer | Command | Covers |
| --- | --- | --- |
| Address/domain | `cargo test -p qr_race_core` | room addresses, 南极 PIN namespace, relays |
| Hub | `cargo test -p qr_race_hub` | rooms, members, relays, TTL, PIN mapping |
| API | `cargo test -p qr_race_api` | auth, lobby, room lifecycle, PIN start |
| Pipeline | `cargo test -p qr_race_pipeline` | hybrid/zxing/CNN modes, SR routing |
| GUI | `flutter test` | connect, persistence, lit banner, inactive strip, QR dialog |

## 10. CI 发布流程

`.github/workflows/release.yml` 在 push `v*` tag 时构建并发布 Release，也支持
`workflow_dispatch` 手动构建（不会创建 Release，用于验证打包链）。

| 平台 | 架构 | runner | 产物 |
| --- | --- | --- | --- |
| Windows | x64 | `windows-latest` | `qr_race-<ver>-windows-x64-release.zip` |
| Windows | ARM64 | `windows-11-arm` | `qr_race-<ver>-windows-arm64-release.zip` |
| Linux | x64 | `ubuntu-latest` | `qr_race-<ver>-linux-x64.tar.gz` |
| Linux | arm64 | `ubuntu-24.04-arm` | `qr_race-<ver>-linux-arm64.tar.gz` |
| macOS | Apple Silicon | `macos-15` | `qr_race-<ver>-macos-arm64.zip` |
| iOS | arm64（未签名） | `macos-15` | `qr_race-<ver>-ios-arm64-unsigned.zip` |
| Android | arm64-v8a / armeabi-v7a / x86_64 | `ubuntu-latest` | `qr_race-<ver>-<abi>-release.apk` |
| Web | wasm | `ubuntu-latest` | `qr_race-<ver>-web.zip` |

要点：

- Flutter 不能从 x64 主机交叉编译 Windows/Linux ARM64，因此 ARM64 使用原生
  `windows-11-arm` / `ubuntu-24.04-arm` runner。Flutter 官方 release manifest
  对 Windows/Linux 只有 x64 SDK，`flutter-action` 无法安装 ARM64 SDK；CI 改为
  按固定 tag 浅克隆 Flutter 框架，让工具链自行下载匹配的 ARM64 Dart SDK 并
  `precache` 对应引擎产物（Windows/Linux 自举步骤分别在 workflow 中）。
  用 x64 SDK 在 ARM64 Windows 上构建会链接到 ARM64 JDK 的 `jvm.lib` 并失败，
  且产物实际是 x64，所以不要走那条路。macOS x86_64 已淘汰，不再产出。
- ORT 1.29 的 GitHub Release 资源已下线，CI 从仓库原本使用的 NuGet 包
  `Microsoft.ML.OnnxRuntime/1.29.0` 提取各 RID 的原生库；Android 仍从 Maven
  下载 ORT AAR。`scripts/ci_fetch_ort.sh` 负责桌面/iOS 部分。
- Android 的 Windows 专用脚本无法在 CI 复用，`scripts/ci_build_android.sh`
  使用 Linux NDK clang/CMake 交叉编译 FFI 与 zxing-cpp。CI 会移除 Gradle
  文件里的国内镜像，直接使用 Google Maven / Maven Central。
- iOS 仓库没有签名材料，产物是 ad-hoc 签名的 `.app` 压缩包；安装前需用自有
  开发者证书重签。`ffi_library.dart` 允许 iOS 从 app bundle 根目录加载 dylib。
- Release 自动生成 release notes，并附带 `SHA256SUMS` 校验文件。

用 gh CLI 查看状态：

```bash
gh workflow run release.yml            # 手动验证，不打 tag、不发版
gh run list --workflow release.yml
gh run view <run-id>
gh run watch <run-id> --exit-status
```

正式发版：

```bash
git tag v1.0.0
git push origin v1.0.0                 # 自动创建 Release 并上传全部产物
```


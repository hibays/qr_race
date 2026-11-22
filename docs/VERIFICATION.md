# Verification

Audit date: 2026-10-20, Windows x64; refreshed 2026-11-22 after the lifecycle,
FFI-safety and performance fixes. This is the evidence behind the README's
claims. It also lists what is **not** verified, so nothing here is mistaken for a
finished product.

## Gates

| gate | command | result |
|---|---|---|
| Rust format | `cargo fmt --all -- --check` | clean |
| Rust lints | `cargo clippy --workspace --all-targets -- -D warnings` | clean |
| Rust tests | `$env:ORT_DYLIB_PATH=".refs/ort129-root/lib/onnxruntime.dll"; cargo test --workspace` | **154 passed, 1 ignored** (2026-11-22) |
| Flutter analyze | `flutter analyze` | no issues |
| Flutter tests | `flutter test` | pass (includes SurfaceTexture matrix projection regression) |
| Windows build | `flutter build windows --release` | built |
| Web build | `flutter build web --release` | built; scan/QR use vendored zxing-wasm |
| Android packages | `pwsh scripts/build_android.ps1` | 3 split release APKs: arm64-v8a 59.6 MB, armeabi-v7a 45.3 MB, x86_64 67.6 MB; each contains FFI/ZXing/ORT/libc++ for its ABI |
| Windows package | `pwsh scripts/build_windows.ps1` | portable ZIP 26.3 MB with `qr_race_gui.exe`, `qr_race_ffi.dll`, `qr_race_server.exe`, `onnxruntime.dll` |
| Web package | `pwsh scripts/build_web.ps1` | ZIP 14.4 MB |
| Binary policy | `git ls-files` | no native `.so`/`.dll`/APK/ZIP committed; `dist/` and `jniLibs/**/*.so` ignored |
| Android device | OnePlus PLF110 (2K phone) / OPD2413 tablet | 1920×1440 selected; PLF110 fast p50 8.3 ms/p95 21.1 ms; OPD2413 ORT scanner fast p50 **11.4 ms** / p95 **27.5 ms**, CNN **8.6 ms**, no Camera2 lifecycle crash |
| Android overlay | same device | hit quadrilateral + CNN candidate box follow the newest frame; bubble shows content and `离线 · 未广播` |
| Android resume | WeChat → back to scanner | Camera2 reopened automatically; frames resumed at 527 after resume |
| Android backend switch | UI menu → zxing-only | frames reset and CNN counter disappeared, confirming a real backend restart |
| Desktop FFI probe | P/Invoke DLL, backend 1 | `qr_scanner_start_backend=0`; camera unavailable (`0x80070005`), error surfaced, stop returns within 1 s |

`ORT_DYLIB_PATH` must point at the runtime under `.refs/ort129-root`; the
`ort` crate uses dynamic loading and otherwise picks up an older system DLL
(e.g. `C:\Windows\System32\onnxruntime.dll`), which fails with
`Unsupported model IR version`. `scripts/verify.ps1` sets this automatically.

### QR generation

- The pure-Rust `qrcode` crate encodes room/relay codes as 2048×2048 **lossless WebP** (error
  correction M, quality 90 / method 4, L8), the same parameters as rcrm's
  bridge. `qr_race_qr` tests decode the WebP back and scan it with the pipeline.
- Native FFI: `dart run tool/qr_probe.dart` against the release DLL produced a
  2452-byte RIFF/VP8L file that Pillow reads as 2048×2048.
- Web QR rendering uses `zxing-wasm` `writeBarcode`, scaled to 2048×2048 and
  encoded as WebP by canvas; the probe returned a 13,616-byte RIFF/WebP.
- The Flutter UI renders these bytes with `Image.memory` and
  `FilterQuality.none`; `qr_flutter` was removed.

### Perturbed fixtures

- `qr_race_fixtures` generates ten deterministic scenes (texture, noise, blur,
  low contrast, gradient, rotation, perspective, small, multi-code, camera-like)
  from `qrcode` symbols; tests assert every expected payload decodes.
- `qr_bench --suite` with zxing-cpp: clean 10.4 ms, rotated 25.2 ms, multi
  29.6 ms, camera-like 15.9 ms (1280×720, single thread). All 10 scenes still
  decode; the benchmark is the whole-frame fast path, not CNN.

### Model conversion

- `tools/caffe_to_onnx.py` parses the WeChat Caffe prototxt/caffemodel with
  generated bindings and writes ONNX directly (no conversion service). The SSD
  extension fields are in `tools/caffe_wechat.proto`.
- SR: `models/sr.onnx` (24 KB) is numerically verified against an independent
  NumPy forward of the same weights, max abs diff **5.5e-06**, shape
  `1×1×447×447` from `1×1×224×224`.
- Detector: `models/detect.onnx` (1.19 MB) loads in ONNX Runtime and returns
  `mbox_loc [1,27648]`, `mbox_conf_flatten [1,13824]`,
  `mbox_priorbox [1,2,27648]`; softmax sums to 1. `DetectionOutput` is omitted;
  decode/NMS is the next step. No Caffe runtime was available for detector
  numeric parity (OpenCV 5 removed `readNetFromCaffe`).

### Linux central server

- Built `qr_race_server` for x86_64 Linux in WSL (Arch) and ran it with a
  generated self-signed certificate on port 18480. `qr_race_server fingerprint
  --cert` and the server log printed the same SHA-256
  (`956fadb0…fe942b`); `curl --cacert` + token-only `POST /v1/auth` returned
  `200`. `scripts/deploy-server-linux.sh --foreground` also generated config,
  certificate, token and fingerprint.
- The script prints URL, host token and fingerprint; certificate SANs include
  the public host, LAN IP, localhost and 127.0.0.1. Ubuntu uses the same binary
  (WSL Arch is the available Linux test environment, not a full Ubuntu host).

### WeChat CNN and tiered scanning

- `qr_race_wechat` is our implementation under `crates/`, not a dependency on
  the registry `wxscan` crate. ONNX weights load from `include_bytes!`; Android
  uses ort rc15 + ONNX Runtime 1.29 on both native targets. `qr_race_detect_lele` compiles a 1.5 MB WASM detector and runs as the zxing-wasm miss fallback in the browser. Tests cover the full pipeline, the tiered fast path
  and a small synthetic symbol through the CNN path.
- Pre-migration device (OnePlus PLF110, rxing) HUD: clear-code fast path 2.9–6.8 ms; CNN
  384 5.5–15.9 ms; tiled far-code pass 21.4 ms (within the 60 ms budget).
  A live 11-vmin QR on the PC screen decoded
  `https://example.test/far-small-live`; the HUD showed fast 2.9 ms / CNN
  21.4 ms. Clear codes never trigger CNN.
- Pre-migration rxing benchmark (20 fast / 10 CNN / 5 tiled iterations): fast p50
  6.8 ms, p95 6.9 ms; CNN 384 p50 5.5 ms, p95 6.9 ms; tiled far p50 21.4 ms,
  p95 21.8 ms.
- Pre-migration rxing real camera run at 1280×720 (1075 frames): HUD p95
  17.4 ms, last 14.6 ms, CNN 59.1 ms, dropped 5 frames; the far code
  `https://example.test/far-small-live` was decoded. This is one measured run,
  not a multi-device distribution.
  ![Real-camera far-code HUD](assets/android-far-p95.png)
- The live far/small case was reproduced with the pre-swap rxing build (p95
  17.4 ms, CNN 59.1 ms, 5/1075 dropped). It is one historical run, not a
  multi-device detection-rate curve; the zxing-cpp/color build needs its own.
- Deterministic fixture suite: 10/10 scenes fully decoded (clean/noise/blur/
  low-contrast/gradient/rotated/perspective/small/multi/camera-like), all on
  the fast path; the separate synthetic small-code test exercises CNN/SR.
- Far-code synthetic sweep (1280×720 textured canvas, QR 50–300 px, box blur
  0/1/2 px): 17/24 combinations decoded. All 160/220/300 px cases hit on the
  fast path; 80–100 px with 1 px blur hit via CNN+SR; 50–60 px with blur, and
  ～120 px at 2 px blur, still miss. This is a distance proxy, not a field
  detection-rate claim.
- Vendored: `crates/cvlite` (WeChat pixel helpers). `zxing-cpp` is a crates.io
  dependency (`0.5.3`) and YUV conversion uses crates.io `yuv` `0.8`.
  `wxscan`/`wxing`/TFLite crates were deleted. See `docs/VENDORED.md`.

### Self-host and Android device

- Desktop self-host now goes through the Rust bridge. The bridge spawns
  `qr_race_server` inside a Windows Job Object with `KILL_ON_JOB_CLOSE`;
  `dart run tool/selfhost_probe.dart` authenticated token-only, and a probe that
  exited without calling `stop` left **no** `qr_race_server` process and port
  18473 closed. Config/accounts/SQLite are reused from
  `%APPDATA%\qr_race\selfhost\desktop`.
- Desktop font fallback follows rcrm: `Microsoft YaHei / PingFang SC / SimHei /
  Noto Sans CJK SC` are applied to the text theme on desktop.
- Real Android device (OnePlus PLF110, `3B163Q00LSK00000`): debug APK installed
  via adb. With `adb reverse tcp:18471 tcp:18471`, the app connected to a server
  started by `scripts/deploy-server.ps1` using `https://127.0.0.1:18471`, the
  certificate fingerprint and a host token; the lobby rendered as `host`.
- Android self-host: `qr_race_embedded` is compiled into
  `libqr_race_ffi.so`. Starting from the UI on port 18443 generated a
  self-signed certificate, reported `https://127.0.0.1:18443` plus fingerprint,
  and “用此账号连接” authenticated with the token into the lobby. 8443 was
  already in use on this device, which is why the UI exposes the port.
- Per-room dynamic member: the host-only `POST /v1/room/guest?address=...`
  endpoint minted `guest-156ec94150ec` with a fresh token; that guest
  authenticated and joined the room, whose member list then showed
  `host` as host and the guest as member. No pre-provisioned member account was
  needed; invitations carry the guest token and a room address.
- Android camera: Camera2 YUV frames are pushed through JNI into Rust. The
  preview is a SurfaceTexture registered with Flutter, so there is no JPEG,
  no rotate_luma, and no per-frame preview copy. Real OnePlus PLF110 run:
  1920×1440 selected, 1289 frames, fast p50 8.3 ms / p95 21.1 ms, CNN 6.1 ms,
  5 dropped frames. The preview is a 1440×1920 portrait SurfaceTexture (not the 1920×1440 sensor frame) and is displayed with the correct aspect; the QR hit box tracks the newest frame;
  the content bubble shows `https://example.test/live-demo-2k` with
  `离线 · 未广播`. Going to WeChat and back reopened Camera2 automatically.
  Evidence: ![Android 2K texture preview](assets/android-2k-texture.png) and
  ![Android resume](assets/android-resume.png).
- Duplicate hits are removed by decoded text as well as raw bytes (Rust), and
  auto-publish keeps a published-text set, so identical results are sent once.
- The FFI scan crate is built without `image-io` (no PNG/BMP decoders on the
  scan path). `image` remains only for the desktop JPEG preview; Android has
  no preview encoding.
- Permission and links: CAMERA runtime dialog with Settings fallback;
  `MANAGE_EXTERNAL_STORAGE` request for arbitrary certificate paths; file picker
  copies into app cache. A `qrrace://connect?...` deep link filled server,
  fingerprint and token in the connect form.
- Auto-publish: scan hits are published without a button; payloads with the same
  prefix (`A:...`, `cam1|...`) update one room slot, different prefixes coexist.
  External links use the Android chooser (WeChat/WeCom/browser) with a copy
  fallback.

## Feature evidence

### Scan pipeline

- Current zxing-cpp fast path (1280×720 synthetic suite): clean 10.4 ms,
  rotated 25.2 ms, multi 29.6 ms, camera-like 15.9 ms. Pre-migration rxing
  numbers in `docs/PERF.md` are historical; Android color timing is pending.
- Multi-code: generated 1280×720 scene with two symbols, pyramid pipeline returns
  both, byte-for-byte.
- Browser scan: vendored `zxing-wasm` reader in `web/scan/`; no rxing and no
  Rust wasm build.
- Browser fake camera: `pwsh -File scripts/browser-scan-probe.ps1` runs Edge
  headless with a fake camera (Y4M of a QR page) and reports
  `HIT:https://example.test/relay`, 640×480, `scan_ms` ≈ 1.7.
- Browser real camera: `pwsh -File scripts/browser-scan-probe.ps1 -RealCamera`
  acquired 1280×720 and zxing-wasm scanned at ~6.9 ms/frame; no QR was in
  view, so a physical hit remains manual.
- Real camera: camera access was enabled and the CLI scanned textured frames at
  1920×1080 (6.01 ms average, ~24 fps input) and 1280×720 (2.89 ms average,
  ~28 fps input); no QR was in view, so a live symbol was not decoded.

### Auth and rooms

- Token login; five bad **TOTP codes** on the legacy `code` path → `429`;
  verified by hub/API tests and a live process. Token-only login has no failure
  counter. TOTP is no longer requested by the UI; the legacy verifier remains
  only for callers that explicitly send a code.
- Room permissions: dark-room entry, host-only light/promote/demote,
  host/co-host-only publish — unit tests plus an HTTP end-to-end test.
- WebSocket: real socket test with a single-use ticket; end-to-end now has
  host + two members, both receive the same relay bytes.

### Persistence

- SQLite store tests cover the `rooms` and `room_pins` tables (upsert, delete,
  clear, reopening the file). Relays are never persisted.
- Real-process restart: create/light/publish → stop → start → rooms and relays
  are gone; `Hub::with_store` clears the tables on startup, and the client must
  recreate the room and re-authenticate. This is by design: rooms are scoped to
  live event sockets so a crash cannot leave addresses or PINs reserved.

### Transport security

- Generated self-signed certificate is reused on restart and its SHA-256 is
  printed.
- TLS integration test performs a real handshake with the certificate trusted by
  the client (no `danger_accept_invalid_certs`).
- Live checks: `curl -k` 200, `curl --cacert` 200, Python with verified TLS
  authenticates, Dart `tool/tls_probe.dart` authenticates with fingerprint
  pinning; a wrong fingerprint fails the handshake.
- CLI integration test publishes through HTTPS using `--cacert`.

### Extensions

- No Python/RustPython runtime, module upload UI, manifest/catalog API, store
  rows or Flutter module models remain. Extension points are Rust traits/events
  documented in `docs/EXTENSIONS.md`.

### Clients

- CLI: image scan + publish, camera scan/publish, `--list-cameras`, `--probe`,
  `--cacert`, tested against a live server.
- Desktop FFI: C ABI state/preview and Dart binding; widget tests for the scan
  page.
- Flutter: connect (including certificate fingerprint), lobby, room, host
  actions, scan page; widget tests at desktop and phone sizes.

## Lifecycle and safety hardening (2026-11-22)

- Windows desktop bridge: the job handle is now closed when the supervised
  server exits and when a poisoned guard prevents installation; no kernel
  handle is leaked per server restart.
- WebSocket presence is registered inside `on_upgrade`, after the handshake
  completes, so a client that disconnects mid-upgrade cannot leave a phantom
  socket that keeps a room alive forever. Registration and idle cleanup both
  lock `hub` before `room_sockets`, closing the close/connect race.
- Idle cleanup: a lit/entered room with no socket is deleted after 300 s;
  dark inventory rooms are untouched. Session/ticket maps are capped at 4096
  with expiry-ordered eviction; guest identities at 2048.
- C ABI: `write_out` rejects lengths that do not fit in `i32` instead of
  wrapping; JNI frame sizes use checked multiplication; preview generation
  rejects a zero width; out-of-range ports are rejected.
- Numeric boundaries: TLS host strings that are not valid DNS names return
  `TlsError::Config` instead of panicking; TOTP digit counts outside 6..=9 are
  validated; frame-area and pixel-index arithmetic cannot overflow.
- Storage errors are logged server-side and returned to clients as a generic
  `storage failure`; raw SQLite messages are no longer exposed over HTTP.
- Performance (release, 4096 entries): `issue_ticket` 621 ns/call,
  `store_session` 229 ns/call; `preview_jpeg` 640×480→480 1.56 ms/call, faster
  than the pre-change 2.26 ms. Lazy pruning plus a `BTreeSet` expiry index
  keeps the credential caps O(log n) at the limit instead of O(n) per call.

## Known gaps

1. **Physical web camera QR is still unverified.** The Web scanner path has
   fake-camera and desktop-camera timing evidence, but no physical QR was held
   in front of a browser camera.
2. **No Python modules.** Removed end-to-end (core/API/store/Flutter); only
   Rust extension seams remain.
3. **Apple capture does not exist.** iOS/macOS cannot be built or verified on
   Windows; Android now has its own Camera2 capture and in-process server.
4. **No browser UI run.** Edge headless drove the scan probe page, but the Flutter
   web UI itself was not manually exercised in a browser.
5. **No remote or CI.** History is the initial scaffold plus implementation
   commits from this session; nothing has been pushed and no CI ran.

## Reproduce

```powershell
cargo fmt --all -- --check
cargo clippy --workspace --all-targets -- -D warnings
$env:ORT_DYLIB_PATH = ".refs/ort129-root/lib/onnxruntime.dll"   # PowerShell
cargo test --workspace

# Web uses vendored zxing-wasm; verify the browser path from the repo root.
pwsh -File scripts/browser-scan-probe.ps1

cd crates/qr_race_gui
flutter analyze
flutter test
flutter build web --release
flutter build windows --release
flutter build apk --debug

# self-host launcher (starts a real server, authenticates, stops it)
dart run tool/selfhost_probe.dart

# Android device (builds, adb reverse, installs, launches)
pwsh -File scripts/android-deploy.ps1 -Port 8443
```












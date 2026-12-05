# Metal Upscaler

A low-latency macOS viewer for capture cards, cameras, windows and displays that **doubles or quadruples the frame rate in real time** using Apple's on-device frame interpolation (VideoToolbox `VTLowLatencyFrameInterpolationConfiguration`).

Typical use: play a 30 FPS console game through a capture card and watch it at 60 FPS on your Mac, or feed the Metal Upscaler window into OBS for a smoother stream.

> The app's UI is currently in Turkish. Menu names below are given as they appear in the app.

## Features

- **Sources** — capture cards / cameras (AVFoundation), any app window or full display (ScreenCaptureKit). Devices are hot-plugged; the last source, format and window are remembered across launches.
- **Frame generation** — 2x or 4x via Apple's low-latency ML frame interpolation. Frames are paced one per vsync for even motion. The multiplier is capped automatically by the screen's refresh rate and by processing time, with a passthrough fallback if anything fails.
- **Audio monitoring** — listen to the capture card's audio with a delay that automatically follows the video latency, so sound and picture stay in sync. The menu also shows the matching **OBS Sync Offset**.
- **Stats overlay** — input/output FPS, interpolation time, end-to-end latency and cadence warnings (⌘I).
- **Minimal window** — the window shows only video; every control lives in the menu bar. The window title stays `Metal Upscaler` so OBS Window Capture keeps finding it.
- Metal rendering with shaders compiled at runtime (no Metal Toolchain download needed).

## Requirements

- Apple Silicon Mac
- macOS 26 or later (low-latency frame interpolation is not available on older systems)
- Xcode 26+ and [XcodeGen](https://github.com/yonaskolb/XcodeGen)

## Building

The Xcode project is generated from `project.yml` and is not checked in.

```bash
brew install xcodegen
```

```bash
xcodegen generate
```

```bash
xcodebuild -project MetalUpscaler.xcodeproj -scheme MetalUpscaler -configuration Release -derivedDataPath build build
```

```bash
open build/Build/Products/Release/MetalUpscaler.app
```

Or open `MetalUpscaler.xcodeproj` in Xcode after `xcodegen generate` and press Run.

### Code signing

By default the app is signed ad-hoc ("Sign to Run Locally"). macOS may then ask for camera / microphone / screen-recording permission again after each rebuild. To avoid that, put your own Apple Team ID in `DEVELOPMENT_TEAM` in `project.yml` (if you build your own fork, also change `bundleIdPrefix` / `PRODUCT_BUNDLE_IDENTIFIER` from `com.ozgurpolat.metalupscaler` to your own), then run `xcodegen generate` again. Don't commit your Team ID if you don't want it public.

## Usage

| Menu | What it does | Shortcut |
|---|---|---|
| **Input** | Pick a device (*Cihazlar*), its format (*Kaynak Formatı*), a window (*Pencereler*) or a display (*Ekranlar*); refresh the list | ⌘R |
| **Frame Generation** | Turn interpolation on/off, choose 2x or 4x | ⌘G, ⌥⌘2, ⌥⌘4 |
| **Audio** | Listen to an audio input (*Sesi Dinle*), choose the input, see the delay and OBS Sync Offset | ⇧⌘L |
| **View** | Full screen, stats overlay, hide cursor | ⌃⌘F, ⌘I |

### Permissions

macOS will ask for:

- **Camera** — capture cards and webcams are camera devices.
- **Microphone** — to monitor the capture card's audio.
- **Screen & System Audio Recording** — only for window / display capture. Restart the app after granting it.

All of these can be changed later in *System Settings › Privacy & Security*.

### Tips

- For even motion, use a frame rate that divides your screen's refresh rate (e.g. 60 FPS on a 60 Hz or 120 Hz screen). The overlay warns when it doesn't.
- With OBS, capture the Metal Upscaler window and take audio directly from the capture card, then set the shown *OBS Sync Offset* on that audio source.

## Performance (MacBook Air M4)

| | 2x | 4x |
|---|---|---|
| 1080p interpolation | ~11 ms | ~33 ms |
| 720p interpolation | ~3 ms | ~10 ms |

1080p30 → 60 runs at 59–61 FPS with ≈41–54 ms end-to-end latency (excluding the capture card's own delay). More details and known limitations are in [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

## Project layout

```
MetalUpscaler/
  Capture/     capture cards (AVCaptureSession) and windows/displays (ScreenCaptureKit)
  Processing/  frame interpolation and statistics
  Rendering/   frame pacing and Metal rendering
  Audio/       audio monitoring with a latency-matched ring buffer
  UI/          SwiftUI app, menus, overlay
  Settings/    persisted settings (UserDefaults)
  Resources/   Info.plist, entitlements
project.yml    XcodeGen project definition
```

## Contributing

Issues and pull requests are welcome. Please keep changes focused, build with Swift 6 strict concurrency (as configured in `project.yml`), and describe how you tested them (source type, resolution, frame rate, Mac model).

## License

[MIT](LICENSE)

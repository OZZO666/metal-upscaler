# Metal Upscaler — Architecture & Notes

## Pipeline

```
FrameSource (Device / Screen) ──VideoFrame──▶ FrameInterpolator ──▶ FrameMailbox (≤6) ──▶ CADisplayLink → MetalRenderer → CAMetalLayer
   capture queue                               processing queue        Mutex                 main run loop, .common mode

Audio input ──▶ AVCaptureAudioDataOutput (48 kHz float) ──▶ AudioRingBuffer (fill = delay) ──▶ AVAudioSourceNode → AVAudioEngine
                                                                   ▲
                       video latency (StatsCollector, 1 Hz) ───────┘
```

- `Capture/` — `FrameSource` protocol, `DeviceFrameSource` (AVCaptureSession, 420v), `ScreenFrameSource` (SCStream), `DeviceCatalog` (video + audio inputs, hot-plug), `ScreenCatalog`, `DeviceFormats`.
- `Processing/` — `FrameInterpolator` (VTFrameProcessor + VTLowLatencyFrameInterpolationConfiguration, 2x/4x, own queues, IOSurface pools, passthrough fallback), `StatsCollector`.
- `Rendering/` — `FrameMailbox` (passthrough = newest frame; paced = one frame per vsync by `notBefore`), `MetalRenderer`, `MetalVideoView` (display link, refresh-rate tracking, cursor auto-hide). Shaders compiled at runtime (`ShaderSource.swift`), so no Metal Toolchain download is needed.
- `Audio/` — `AudioMonitor`, `AudioRingBuffer` (lock-free SPSC).
- `UI/` — `AppModel` (@MainActor @Observable), `AppCommands` (all menus), `ContentView`, `PermissionAlert`.
- `Settings/` — `AppSettings` (UserDefaults).

## Milestones

1. ✅ Skeleton, menus, device listing + hot-plug, format selection, Metal passthrough, persisted settings.
2. ✅ ScreenCaptureKit windows/displays (own app excluded), screen-recording permission alert, window re-found by app+title after relaunch, stream follows window resizes.
3. ✅ Frame generation (2x / 4x) + paced presentation + stats overlay.
4. ✅ Audio monitoring with delay matched to video latency; delay and OBS Sync Offset shown in the overlay and Audio menu.

## Measurements (MacBook Air M4, macOS 27.2)

| | 2x | 4x |
|---|---|---|
| 1080p interpolation | ~11 ms (≈19 ms in app) | ~33 ms (≈50 ms in app) |
| 720p interpolation | ~3 ms | ~10 ms |

- 1080p30 → 60: output 59–61 FPS, end-to-end latency ≈ 41–54 ms (excluding the capture card's own delay).
- 4x is capped automatically: by the refresh rate of the screen the window is on, and to 2x when processing exceeds 85 % of the input frame interval.
- Session start: ~0.1–0.9 s (ML model load), done off the main thread.
- Audio: ~11 ms output latency; buffer tracks the video latency within ±5 ms.

## Known limitations

- Rendering runs on the main run loop; heavy main-thread work could occasionally delay a frame. Moving it to a dedicated render thread (CAMetalDisplayLink) is the next step if stutter shows up.
- Frame rates that don't divide the refresh rate (e.g. 60 FPS on 100 Hz) show uneven cadence; the overlay warns. For streaming, use a 60 Hz (or 120 Hz) screen.
- Audio drift between capture and output clocks is corrected by small skips/inserts (rare, possibly a tiny click every few minutes).
- The 4x → 2x performance fallback is sticky until the source, resolution or multiplier changes.
- A capture card that reports a runtime error is restarted automatically (up to 3 times a minute), then left stopped with a message; ⌘R retries.
- Ad-hoc signing: macOS may re-ask camera/microphone/screen permissions after rebuilds. Set `DEVELOPMENT_TEAM` in `project.yml` to avoid that.

## Build & logs

See the [README](../README.md#building) for build steps.

Logs: `log show --last 5m --predicate 'subsystem == "com.ozgurpolat.metalupscaler"' --style compact`

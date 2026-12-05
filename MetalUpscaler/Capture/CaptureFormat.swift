import AVFoundation

/// A user-selectable resolution / frame-rate pair for a capture device.
struct CaptureFormatOption: Hashable, Sendable, Identifiable {
    let width: Int
    let height: Int
    let fps: Double

    var id: String { "\(width)x\(height)@\(Self.fpsLabel(fps))" }
    var title: String { "\(width)x\(height) @ \(Self.fpsLabel(fps))" }

    static func fpsLabel(_ fps: Double) -> String {
        abs(fps.rounded() - fps) < 0.01 ? String(Int(fps.rounded())) : String(format: "%.2f", fps)
    }
}

/// Helpers for enumerating and applying `AVCaptureDevice` formats.
/// Not actor-isolated: called on the main actor for listing and on the
/// capture session queue for applying.
enum DeviceFormats {
    private static let standardRates: [Double] = [24, 25, 30, 50, 60, 120]

    static func options(for device: AVCaptureDevice) -> [CaptureFormatOption] {
        var result = Set<CaptureFormatOption>()
        for format in device.formats {
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            guard dims.width > 0, dims.height > 0 else { continue }
            for range in format.videoSupportedFrameRateRanges {
                var rates = standardRates.filter {
                    $0 >= range.minFrameRate - 0.01 && $0 <= range.maxFrameRate + 0.01
                }
                // Keep non-standard maxima such as 59.94.
                if !rates.contains(where: { abs($0 - range.maxFrameRate) < 0.01 }) {
                    rates.append(range.maxFrameRate)
                }
                for fps in rates where fps >= 1 {
                    result.insert(.init(width: Int(dims.width), height: Int(dims.height), fps: fps))
                }
            }
        }
        return result.sorted {
            if $0.width * $0.height != $1.width * $1.height { return $0.width * $0.height > $1.width * $1.height }
            return $0.fps > $1.fps
        }
    }

    /// 1920x1080 at the highest available rate, otherwise the resolution
    /// closest to 1080p.
    static func defaultOption(from options: [CaptureFormatOption]) -> CaptureFormatOption? {
        if let hd = options.filter({ $0.width == 1920 && $0.height == 1080 }).max(by: { $0.fps < $1.fps }) {
            return hd
        }
        let target = 1920 * 1080
        return options.min {
            let a = abs($0.width * $0.height - target), b = abs($1.width * $1.height - target)
            return a != b ? a < b : $0.fps > $1.fps
        }
    }

    /// Resolves `option` to a concrete device format and frame duration.
    /// Prefers formats whose native subtype matches `preferredSubtype` so the
    /// output does not need a pixel-format conversion.
    static func resolve(_ option: CaptureFormatOption, on device: AVCaptureDevice,
                        preferredSubtype: OSType?) -> (format: AVCaptureDevice.Format, duration: CMTime)? {
        var candidates: [(AVCaptureDevice.Format, AVFrameRateRange)] = []
        for format in device.formats {
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            guard Int(dims.width) == option.width, Int(dims.height) == option.height else { continue }
            if let range = format.videoSupportedFrameRateRanges.first(where: {
                option.fps >= $0.minFrameRate - 0.01 && option.fps <= $0.maxFrameRate + 0.01
            }) {
                candidates.append((format, range))
            }
        }
        let match = candidates.first {
            CMFormatDescriptionGetMediaSubType($0.0.formatDescription) == preferredSubtype
        } ?? candidates.first
        guard let (format, range) = match else { return nil }

        let duration: CMTime
        if abs(range.maxFrameRate - option.fps) < 0.01 {
            duration = range.minFrameDuration
        } else if abs(range.minFrameRate - option.fps) < 0.01 {
            duration = range.maxFrameDuration
        } else {
            duration = CMTime(value: 1_000, timescale: CMTimeScale((option.fps * 1_000).rounded()))
        }
        return (format, duration)
    }

    /// Sets format + frame duration. The caller must hold
    /// `lockForConfiguration()` and keep holding it until the session is
    /// running, otherwise AVCaptureSession resets the frame rate on start.
    static func apply(_ resolved: (format: AVCaptureDevice.Format, duration: CMTime), to device: AVCaptureDevice) {
        if device.activeFormat != resolved.format {
            device.activeFormat = resolved.format
        }
        device.activeVideoMinFrameDuration = resolved.duration
        device.activeVideoMaxFrameDuration = resolved.duration
    }
}

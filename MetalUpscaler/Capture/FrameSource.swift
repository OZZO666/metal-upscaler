import CoreMedia
import CoreVideo
import QuartzCore

/// One decoded video frame flowing through the pipeline.
///
/// `CVPixelBuffer` is not `Sendable`, but buffers are never mutated after
/// capture/processing, so handing them across queues is safe.
struct VideoFrame: @unchecked Sendable {
    let pixelBuffer: CVPixelBuffer
    /// Presentation timestamp reported by the source.
    let presentationTime: CMTime
    /// `CACurrentMediaTime()` when the frame reached our process.
    let arrivalTime: CFTimeInterval
    /// True for frames synthesized by frame interpolation.
    let isInterpolated: Bool
    /// Paced playback: earliest `CACurrentMediaTime` this frame may be shown.
    /// nil = passthrough (show the newest frame as soon as possible).
    var notBefore: CFTimeInterval? = nil

    var width: Int { CVPixelBufferGetWidth(pixelBuffer) }
    var height: Int { CVPixelBufferGetHeight(pixelBuffer) }
}

typealias FrameSink = @Sendable (VideoFrame) -> Void

enum FrameSourceEvent: Sendable {
    /// The source stopped by itself (device unplugged, runtime error...).
    case interrupted(String)
}

typealias FrameSourceEventHandler = @Sendable (FrameSourceEvent) -> Void

/// Common interface for capture devices (AVFoundation) and screen/window
/// capture (ScreenCaptureKit, Milestone 2).
protocol FrameSource: AnyObject, Sendable {
    func start() async throws
    func stop() async
}

enum FrameSourceError: LocalizedError {
    case deviceNotFound
    case cannotAddInput
    case cannotAddOutput
    case permissionDenied
    case screenPermissionDenied
    case windowNotFound
    case displayNotFound

    var errorDescription: String? {
        switch self {
        case .deviceNotFound: "Device not found."
        case .cannotAddInput: "Could not add the device to the capture session."
        case .cannotAddOutput: "Could not create the video output."
        case .permissionDenied: "Camera permission denied."
        case .screenPermissionDenied: "No screen recording permission."
        case .windowNotFound: "Window not found (it may have been closed)."
        case .displayNotFound: "Display not found."
        }
    }
}

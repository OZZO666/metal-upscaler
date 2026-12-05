import CoreMedia
import QuartzCore
import ScreenCaptureKit

enum ScreenTarget: Hashable, Sendable {
    case window(CGWindowID)
    case display(CGDirectDisplayID)
}

/// Captures a window or a display with ScreenCaptureKit.
///
/// `start()`/`stop()` are serialized by `AppModel`; the stream reference is
/// additionally guarded by `lock` because the output queue reads it to
/// follow window resizes.
final class ScreenFrameSource: NSObject, FrameSource, @unchecked Sendable {
    private let target: ScreenTarget
    private let fps: Int
    private let sink: FrameSink
    private let onEvent: FrameSourceEventHandler
    private let outputQueue = DispatchQueue(label: "metalupscaler.screen.output", qos: .userInteractive)

    private let lock = NSLock()
    private var stream: SCStream?
    private var configuredSize = (width: 0, height: 0)
    private var resizePending = false
    private var stopping = false

    init(target: ScreenTarget, fps: Int, sink: @escaping FrameSink, onEvent: @escaping FrameSourceEventHandler) {
        self.target = target
        self.fps = fps
        self.sink = sink
        self.onEvent = onEvent
        super.init()
    }

    func start() async throws {
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            throw Self.map(error)
        }

        let filter: SCContentFilter
        switch target {
        case .window(let id):
            guard let window = content.windows.first(where: { $0.windowID == id }) else {
                throw FrameSourceError.windowNotFound
            }
            filter = SCContentFilter(desktopIndependentWindow: window)
        case .display(let id):
            guard let display = content.displays.first(where: { $0.displayID == id }) else {
                throw FrameSourceError.displayNotFound
            }
            // Never capture ourselves (avoids an infinite mirror).
            let ownApps = content.applications.filter { $0.processID == getpid() }
            filter = SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: [])
        }

        let scale = CGFloat(filter.pointPixelScale)
        let width = max(Int((filter.contentRect.width * scale).rounded()), 2)
        let height = max(Int((filter.contentRect.height * scale).rounded()), 2)

        let stream = SCStream(filter: filter, configuration: makeConfiguration(width: width, height: height),
                              delegate: self)
        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: outputQueue)
            try await stream.startCapture()
        } catch {
            throw Self.map(error)
        }
        lock.withLock {
            self.stream = stream
            configuredSize = (width, height)
        }
    }

    func stop() async {
        let stream: SCStream? = lock.withLock {
            stopping = true
            defer { self.stream = nil }
            return self.stream
        }
        try? await stream?.stopCapture()
    }

    // MARK: - Helpers

    private func makeConfiguration(width: Int, height: Int) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = width
        config.height = height
        config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        config.colorMatrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2
        config.colorSpaceName = CGColorSpace.itur_709
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        config.queueDepth = 4
        config.showsCursor = false
        config.scalesToFit = true
        config.preservesAspectRatio = true
        config.ignoreShadowsSingleWindow = true
        config.captureResolution = .best
        config.capturesAudio = false
        return config
    }

    private static func map(_ error: Error) -> Error {
        if let scError = error as? SCStreamError, scError.code == .userDeclined {
            return FrameSourceError.screenPermissionDenied
        }
        return error
    }

    /// Window capture: when the source window changes size, reconfigure the
    /// stream so the output keeps the window's native pixel size.
    private func followResize(_ info: [SCStreamFrameInfo: Any]) {
        guard case .window = target,
              let rectDictionary = info[.contentRect] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: rectDictionary),
              let contentScale = info[.contentScale] as? CGFloat, contentScale > 0,
              let scaleFactor = info[.scaleFactor] as? CGFloat else { return }

        let width = Int((rect.width / contentScale * scaleFactor).rounded())
        let height = Int((rect.height / contentScale * scaleFactor).rounded())
        guard width >= 2, height >= 2 else { return }

        let stream: SCStream? = lock.withLock {
            guard let stream, !resizePending, !stopping,
                  abs(width - configuredSize.width) > 2 || abs(height - configuredSize.height) > 2 else { return nil }
            resizePending = true
            configuredSize = (width, height)
            return stream
        }
        guard let stream else { return }
        stream.updateConfiguration(makeConfiguration(width: width, height: height)) { [weak self] _ in
            guard let self else { return }
            self.lock.withLock { self.resizePending = false }
        }
    }
}

extension ScreenFrameSource: SCStreamOutput, SCStreamDelegate {
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first,
              let rawStatus = info[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete,
              let pixelBuffer = sampleBuffer.imageBuffer else { return }

        followResize(info)
        sink(VideoFrame(pixelBuffer: pixelBuffer,
                        presentationTime: sampleBuffer.presentationTimeStamp,
                        arrivalTime: CACurrentMediaTime(),
                        isInterpolated: false))
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let wasStopping = lock.withLock { stopping }
        guard !wasStopping else { return }
        let message: String
        switch target {
        case .window: message = "The window was closed or can no longer be captured."
        case .display: message = "Display capture stopped: \(error.localizedDescription)"
        }
        onEvent(.interrupted(message))
    }
}

import AVFoundation
import QuartzCore
import os

/// Captures from a camera / capture card via AVCaptureSession.
///
/// All session mutation happens on `sessionQueue`; frames are delivered on
/// `outputQueue`. Mutable state is confined to those queues, hence
/// `@unchecked Sendable`.
final class DeviceFrameSource: NSObject, FrameSource, @unchecked Sendable {
    /// Bi-planar 4:2:0 is the native format of most capture cards, is cheap to
    /// render (Y + CbCr textures) and is what VideoToolbox processors accept.
    static let preferredPixelFormats: [OSType] = [
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        kCVPixelFormatType_32BGRA,
    ]

    let deviceID: String
    private let format: CaptureFormatOption?
    private let sink: FrameSink
    private let onEvent: FrameSourceEventHandler

    private let sessionQueue = DispatchQueue(label: "metalupscaler.device.session")
    private let outputQueue = DispatchQueue(label: "metalupscaler.device.output", qos: .userInteractive)
    private let session = AVCaptureSession()
    private var observers: [NSObjectProtocol] = []

    init(deviceID: String, format: CaptureFormatOption?,
         sink: @escaping FrameSink, onEvent: @escaping FrameSourceEventHandler) {
        self.deviceID = deviceID
        self.format = format
        self.sink = sink
        self.onEvent = onEvent
        super.init()
    }

    func start() async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            sessionQueue.async {
                do {
                    try self.configureAndStart()
                    cont.resume()
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    func stop() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            sessionQueue.async {
                self.observers.forEach(NotificationCenter.default.removeObserver)
                self.observers.removeAll()
                if self.session.isRunning { self.session.stopRunning() }
                self.session.beginConfiguration()
                self.session.inputs.forEach(self.session.removeInput)
                self.session.outputs.forEach(self.session.removeOutput)
                self.session.commitConfiguration()
                cont.resume()
            }
        }
    }

    // MARK: - Session queue

    private func configureAndStart() throws {
        guard let device = AVCaptureDevice(uniqueID: deviceID) else { throw FrameSourceError.deviceNotFound }
        let input = try AVCaptureDeviceInput(device: device)

        session.beginConfiguration()
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            throw FrameSourceError.cannotAddInput
        }
        session.addInput(input)

        let output = AVCaptureVideoDataOutput()
        output.alwaysDiscardsLateVideoFrames = true
        let available = Set(output.availableVideoPixelFormatTypes)
        let pixelFormat = Self.preferredPixelFormats.first(where: available.contains)
            ?? kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: pixelFormat]
        output.setSampleBufferDelegate(self, queue: outputQueue)
        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            throw FrameSourceError.cannotAddOutput
        }
        session.addOutput(output)

        let resolved = format.flatMap { DeviceFormats.resolve($0, on: device, preferredSubtype: pixelFormat) }

        // Apple: to keep a manually chosen activeFormat / frame rate, lock the
        // device, set it, start the session, and only then unlock. Otherwise
        // the session re-applies its preset on start (we saw 1080p60 → 20 FPS).
        let locked = (try? device.lockForConfiguration()) != nil
        if locked, let resolved { DeviceFormats.apply(resolved, to: device) }
        session.commitConfiguration()

        let onEvent = self.onEvent
        observers.append(NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil
        ) { note in
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? Error
            onEvent(.interrupted(error?.localizedDescription ?? "Capture oturumu hata verdi."))
        })

        session.startRunning()

        // Belt and braces: verify after start and re-apply if it was reset.
        if let resolved, locked,
           device.activeFormat != resolved.format
            || device.activeVideoMinFrameDuration != resolved.duration {
            DeviceFormats.apply(resolved, to: device)
        }
        if locked { device.unlockForConfiguration() }

        let dims = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
        let summary = "started \(device.localizedName) requested=\(format?.id ?? "default") locked=\(locked) "
            + "active=\(dims.width)x\(dims.height) minDur=\(device.activeVideoMinFrameDuration.seconds) "
            + "maxDur=\(device.activeVideoMaxFrameDuration.seconds) resolvedDur=\(resolved?.duration.seconds ?? -1)"
        Self.log.notice("\(summary, privacy: .public)")
    }

    private static let log = Logger(subsystem: "com.ozgurpolat.metalupscaler", category: "device")
}

extension DeviceFrameSource: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        sink(VideoFrame(pixelBuffer: pixelBuffer,
                        presentationTime: CMSampleBufferGetPresentationTimeStamp(sampleBuffer),
                        arrivalTime: CACurrentMediaTime(),
                        isInterpolated: false))
    }
}

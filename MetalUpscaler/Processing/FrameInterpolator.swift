import CoreMedia
import CoreVideo
import QuartzCore
import Synchronization
import VideoToolbox
import os

private let log = Logger(subsystem: "com.ozgurpolat.metalupscaler", category: "interp")

/// Why the effective multiplier is lower than the one the user picked.
enum MultiplierLimit: Sendable, Equatable {
    /// The display cannot show more frames (e.g. 4x of 30 FPS on a 60 Hz screen).
    case display(refreshRate: Int)
    /// Generating the extra frames takes longer than one input frame interval.
    case performance
}

enum InterpolationState: Sendable, Equatable {
    case off
    case waitingForSource
    case preparing
    case active(inputFPS: Int, outputFPS: Int, multiplier: Int, limit: MultiplierLimit?)
    /// Even 2x would exceed the display refresh rate.
    case sourceTooFast(inputFPS: Int)
    case unsupported
    case failed(String)
}

/// Multiplies the frame rate (2x or 4x) with VideoToolbox low-latency frame
/// interpolation (`VTLowLatencyFrameInterpolationConfiguration`).
///
/// For every real frame N it emits the N-1 → N in-between frames (phases
/// 1/m … (m-1)/m) followed by N, tagged with `notBefore` times one output
/// interval apart so the renderer shows them evenly spaced. The effective
/// multiplier drops from 4x to 2x when the display or the processing budget
/// can't keep up. Anything unexpected falls back to passthrough.
///
/// Threading: `submit` is called on the capture queue. All VideoToolbox work
/// runs on `processingQueue` (session start on `setupQueue`, since it loads an
/// ML model and can take ~1 s). Properties marked "processing queue" are only
/// touched there; cross-thread flags live in `shared`.
final class FrameInterpolator: @unchecked Sendable {
    static var isSupported: Bool { VTLowLatencyFrameInterpolationConfiguration.isSupported }
    static let supportedMultipliers = [2, 4]

    private static let pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    /// Real frames further apart than this are not interpolated (e.g. a
    /// static window that only delivers frames on change).
    private static let maxPairGap: Double = 0.1
    private static let maxBacklog = 2
    /// Processing may use at most this share of the input frame interval.
    private static let processingBudget = 0.85

    private struct Shared {
        var enabled = false
        var multiplier = 2
        var maxOutputFPS = 60.0
        var pending = 0
        var state: InterpolationState = .off
        var onStateChange: (@Sendable (InterpolationState) -> Void)?
    }

    private let output: FrameSink
    private let stats: StatsCollector
    private let shared = Mutex(Shared())
    private let processingQueue = DispatchQueue(label: "metalupscaler.interp.process", qos: .userInteractive)
    private let setupQueue = DispatchQueue(label: "metalupscaler.interp.setup", qos: .userInitiated)

    // Processing queue only.
    private var session: Session?
    private var preparingKey: SessionKey?
    private var generation = 0
    private var previous: VideoFrame?
    private var lastPTS: CMTime?
    private var lastArrival: CFTimeInterval?
    private var interval: Double = 1.0 / 30
    private var processingMs = (average: 0.0, samples: 0)
    /// Sticky once 4x proved too slow for the current source.
    private var performanceLimited = false
    private var counters = (submitted: 0, interpolated: 0, passthrough: 0, lastLog: CACurrentMediaTime())

    init(output: @escaping FrameSink, stats: StatsCollector) {
        self.output = output
        self.stats = stats
    }

    // MARK: - Control (any thread)

    func setStateHandler(_ handler: @escaping @Sendable (InterpolationState) -> Void) {
        let state = shared.withLock {
            $0.onStateChange = handler
            return $0.state
        }
        handler(state)
    }

    func setEnabled(_ enabled: Bool) {
        guard Self.isSupported else {
            setState(.unsupported)
            return
        }
        shared.withLock { $0.enabled = enabled }
        log.notice("setEnabled(\(enabled))")
        if enabled {
            setState(.waitingForSource)
        } else {
            setState(.off)
            processingQueue.async { self.teardown() }
        }
    }

    func setMultiplier(_ multiplier: Int) {
        let value = Self.supportedMultipliers.contains(multiplier) ? multiplier : 2
        shared.withLock { $0.multiplier = value }
        log.notice("setMultiplier(\(value))")
        processingQueue.async { self.resetMeasurements() }
    }

    func setMaxOutputFPS(_ fps: Double) {
        shared.withLock { $0.maxOutputFPS = max(fps, 30) }
    }

    /// Call when the source changes so frames of different sources are never blended.
    func reset() {
        processingQueue.async {
            self.previous = nil
            self.lastPTS = nil
            self.lastArrival = nil
            self.interval = 1.0 / 30
            self.resetMeasurements()
        }
        if shared.withLock({ $0.enabled }) { setState(.waitingForSource) }
    }

    // MARK: - Input (capture queue)

    func submit(_ frame: VideoFrame) {
        let decision: (enabled: Bool, interpolate: Bool) = shared.withLock {
            guard $0.enabled else { return (false, false) }
            $0.pending += 1
            return (true, $0.pending <= Self.maxBacklog)
        }
        guard decision.enabled else {
            output(frame)
            return
        }
        processingQueue.async {
            self.process(frame, allowInterpolation: decision.interpolate)
            self.shared.withLock { $0.pending -= 1 }
        }
    }

    // MARK: - Processing queue

    private func process(_ frame: VideoFrame, allowInterpolation: Bool) {
        counters.submitted += 1
        logCountersIfNeeded()
        let (enabled, requested, maxOutputFPS) = shared.withLock { ($0.enabled, $0.multiplier, $0.maxOutputFPS) }
        guard enabled else {
            counters.passthrough += 1
            output(frame)
            return
        }
        updateInterval(with: frame)

        let inputFPS = 1.0 / interval
        let (multiplier, limit) = effectiveMultiplier(requested: requested, inputFPS: inputFPS,
                                                      maxOutputFPS: maxOutputFPS)
        guard multiplier >= 2 else {
            setState(.sourceTooFast(inputFPS: Int(inputFPS.rounded())))
            previous = nil
            output(frame)
            return
        }

        let key = SessionKey(width: frame.width, height: frame.height, multiplier: multiplier)
        guard let session = readySession(for: key) else {
            setState(.preparing)
            previous = nil
            output(frame)
            return
        }

        guard let source = session.prepareSource(frame.pixelBuffer) else {
            fail("Could not convert the source frame")
            output(frame)
            return
        }
        let current = VideoFrame(pixelBuffer: source, presentationTime: frame.presentationTime,
                                 arrivalTime: frame.arrivalTime, isInterpolated: false)
        defer { previous = current }

        guard allowInterpolation, let previous,
              frame.arrivalTime - previous.arrivalTime < Self.maxPairGap else {
            output(frame)
            return
        }

        let start = CACurrentMediaTime()
        switch session.interpolate(previous: previous, current: current) {
        case .success(let generated):
            counters.interpolated += 1
            // Stamp display times *after* processing: stamping before made the
            // real frame look overdue on arrival, so the renderer skipped the
            // interpolated frames (60 generated, 30 shown).
            let done = CACurrentMediaTime()
            recordProcessing(milliseconds: (done - start) * 1000, multiplier: multiplier)
            let step = interval / Double(multiplier)
            for (index, generatedFrame) in generated.enumerated() {
                let offset = index == 0 ? 0 : Double(index) * step - 0.002
                output(VideoFrame(pixelBuffer: generatedFrame.buffer, presentationTime: generatedFrame.pts,
                                  arrivalTime: frame.arrivalTime, isInterpolated: true,
                                  notBefore: done + offset))
            }
            var real = frame
            real.notBefore = done + Double(multiplier - 1) * step - 0.002
            output(real)
            let fps = Int(inputFPS.rounded())
            setState(.active(inputFPS: fps, outputFPS: fps * multiplier, multiplier: multiplier, limit: limit))
        case .failure(let error):
            fail(error.localizedDescription)
            output(frame)
        }
    }

    /// Highest supported multiplier ≤ `requested` that the display can show
    /// and the hardware can produce in time.
    private func effectiveMultiplier(requested: Int, inputFPS: Double,
                                     maxOutputFPS: Double) -> (Int, MultiplierLimit?) {
        let displayCap = Int((maxOutputFPS * 1.15 / inputFPS).rounded(.down))
        var limit: MultiplierLimit?
        var multiplier = requested
        if multiplier > displayCap {
            multiplier = Self.supportedMultipliers.filter { $0 <= displayCap }.max() ?? 0
            limit = .display(refreshRate: Int(maxOutputFPS.rounded()))
        }
        if multiplier > 2, performanceLimited {
            multiplier = 2
            limit = .performance
        }
        return (multiplier, limit)
    }

    private func recordProcessing(milliseconds: Double, multiplier: Int) {
        stats.recordInterpolation(milliseconds: milliseconds)
        processingMs.samples += 1
        processingMs.average = processingMs.samples == 1
            ? milliseconds : processingMs.average * 0.8 + milliseconds * 0.2
        let budget = interval * 1000 * Self.processingBudget
        if multiplier > 2, !performanceLimited, processingMs.samples >= 8, processingMs.average > budget {
            performanceLimited = true
            log.notice("4x too slow: \(self.processingMs.average) ms > budget \(budget) ms; falling back to 2x")
        }
    }

    private func resetMeasurements() {
        processingMs = (0, 0)
        performanceLimited = false
    }

    private func logCountersIfNeeded() {
        let now = CACurrentMediaTime()
        guard now - counters.lastLog >= 2 else { return }
        let state = shared.withLock { $0.state }
        log.notice("2s: submitted=\(self.counters.submitted) interpolated=\(self.counters.interpolated) passthrough=\(self.counters.passthrough) intervalMs=\(self.interval * 1000) procMs=\(self.processingMs.average) state=\(String(describing: state), privacy: .public)")
        counters = (0, 0, 0, now)
    }

    private func updateInterval(with frame: VideoFrame) {
        var delta: Double?
        if let lastPTS, frame.presentationTime.isValid, lastPTS.isValid {
            delta = (frame.presentationTime - lastPTS).seconds
        } else if let lastArrival {
            delta = frame.arrivalTime - lastArrival
        }
        lastPTS = frame.presentationTime
        lastArrival = frame.arrivalTime
        guard let delta, delta > 0.004, delta < 0.1 else { return }
        interval = interval * 0.9 + delta * 0.1
    }

    /// Returns the ready session for `key`, or kicks off (re)creation and returns nil.
    private func readySession(for key: SessionKey) -> Session? {
        if let session, session.key == key { return session }
        if preparingKey == key { return nil }

        if let session, session.key.width != key.width || session.key.height != key.height {
            resetMeasurements()
        }
        session?.end()
        session = nil
        preparingKey = key
        let generation = self.generation

        setupQueue.async {
            let result = Result { try Session(key: key, pixelFormat: Self.pixelFormat) }
            self.processingQueue.async {
                switch result {
                case .success(let newSession):
                    guard generation == self.generation, self.preparingKey == key,
                          self.shared.withLock({ $0.enabled }) else {
                        newSession.end()
                        return
                    }
                    self.session = newSession
                    self.preparingKey = nil
                    log.notice("session ready \(key.width)x\(key.height) \(key.multiplier)x")
                case .failure(let error):
                    guard generation == self.generation else { return }
                    self.preparingKey = nil
                    self.fail(error.localizedDescription)
                }
            }
        }
        return nil
    }

    private func teardown() {
        generation += 1
        session?.end()
        session = nil
        preparingKey = nil
        previous = nil
        lastPTS = nil
        lastArrival = nil
        resetMeasurements()
    }

    private func fail(_ message: String) {
        log.error("failed: \(message, privacy: .public)")
        shared.withLock { $0.enabled = false }
        teardown()
        setState(.failed(message))
    }

    private func setState(_ state: InterpolationState) {
        let handler: (@Sendable (InterpolationState) -> Void)? = shared.withLock {
            guard $0.state != state else { return nil }
            $0.state = state
            return $0.onStateChange
        }
        if handler != nil { log.notice("state -> \(String(describing: state), privacy: .public)") }
        handler?(state)
    }
}

// MARK: - Session

private struct SessionKey: Equatable, Sendable {
    let width: Int
    let height: Int
    let multiplier: Int
}

private enum InterpolatorError: LocalizedError {
    case configuration
    case pool
    case parameters
    case timeout

    var errorDescription: String? {
        switch self {
        case .configuration: "This resolution is not supported"
        case .pool: "Could not create the buffer pool"
        case .parameters: "Could not create parameters"
        case .timeout: "Processing timed out"
        }
    }
}

/// One started `VTFrameProcessor` session plus its buffer pools. Created on
/// the setup queue, then used only on the processing queue.
private final class Session: @unchecked Sendable {
    private final class Completion: @unchecked Sendable {
        let semaphore = DispatchSemaphore(value: 0)
        var error: Error?
    }

    let key: SessionKey
    private let processor = VTFrameProcessor()
    private let destinationPool: CVPixelBufferPool
    private let sourcePool: CVPixelBufferPool
    private let pixelFormat: OSType
    private let phases: [Float]
    private var transferSession: VTPixelTransferSession?
    /// Set while a `process` call has timed out but not completed yet.
    private var abandoned: Completion?

    init(key: SessionKey, pixelFormat: OSType) throws {
        let count = key.multiplier - 1
        guard let configuration = VTLowLatencyFrameInterpolationConfiguration(
            frameWidth: key.width, frameHeight: key.height, numberOfInterpolatedFrames: count),
              configuration.supportedPixelFormats.contains(pixelFormat) else {
            throw InterpolatorError.configuration
        }
        guard let destinationPool = Self.makePool(configuration.destinationPixelBufferAttributes,
                                                  minimumCount: 4 * count + 2),
              let sourcePool = Self.makePool(configuration.sourcePixelBufferAttributes, minimumCount: 4) else {
            throw InterpolatorError.pool
        }
        self.key = key
        self.pixelFormat = pixelFormat
        self.destinationPool = destinationPool
        self.sourcePool = sourcePool
        self.phases = (1...count).map { Float($0) / Float(key.multiplier) }
        try processor.startSession(configuration: configuration)
    }

    func end() {
        // Never end the session (or let its buffers go) while VideoToolbox
        // may still be writing into them after a timeout.
        if let abandoned {
            _ = abandoned.semaphore.wait(timeout: .now() + 1)
            self.abandoned = nil
        }
        processor.endSession()
        if let transferSession {
            VTPixelTransferSessionInvalidate(transferSession)
            self.transferSession = nil
        }
    }

    /// Returns `buffer` if VideoToolbox can take it as-is, otherwise a
    /// converted copy (pixel format / size / IOSurface backing).
    func prepareSource(_ buffer: CVPixelBuffer) -> CVPixelBuffer? {
        if CVPixelBufferGetPixelFormatType(buffer) == pixelFormat,
           CVPixelBufferGetWidth(buffer) == key.width,
           CVPixelBufferGetHeight(buffer) == key.height,
           CVPixelBufferGetIOSurface(buffer) != nil {
            return buffer
        }
        if transferSession == nil {
            var session: VTPixelTransferSession?
            VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session)
            transferSession = session
        }
        guard let transferSession, let converted = Self.buffer(from: sourcePool) else { return nil }
        guard VTPixelTransferSessionTransferImage(transferSession, from: buffer, to: converted) == noErr else {
            return nil
        }
        return converted
    }

    /// Generates the in-between frames, in display order.
    func interpolate(previous: VideoFrame, current: VideoFrame)
        -> Result<[(buffer: CVPixelBuffer, pts: CMTime)], Error> {
        let span = current.presentationTime - previous.presentationTime
        var outputs: [(buffer: CVPixelBuffer, pts: CMTime)] = []
        var destinationFrames: [VTFrameProcessorFrame] = []
        for phase in phases {
            let pts = previous.presentationTime + CMTimeMultiplyByFloat64(span, multiplier: Double(phase))
            guard let buffer = Self.buffer(from: destinationPool),
                  let frame = VTFrameProcessorFrame(buffer: buffer, presentationTimeStamp: pts) else {
                return .failure(InterpolatorError.pool)
            }
            outputs.append((buffer, pts))
            destinationFrames.append(frame)
        }
        guard let previousFrame = VTFrameProcessorFrame(buffer: previous.pixelBuffer,
                                                        presentationTimeStamp: previous.presentationTime),
              let sourceFrame = VTFrameProcessorFrame(buffer: current.pixelBuffer,
                                                      presentationTimeStamp: current.presentationTime),
              let parameters = VTLowLatencyFrameInterpolationParameters(
                sourceFrame: sourceFrame, previousFrame: previousFrame,
                interpolationPhase: phases, destinationFrames: destinationFrames) else {
            return .failure(InterpolatorError.parameters)
        }

        let completion = Completion()
        processor.process(parameters: parameters) { _, error in
            completion.error = error
            completion.semaphore.signal()
        }
        // We are on a dedicated serial queue; waiting keeps frames in order.
        guard completion.semaphore.wait(timeout: .now() + 0.5) == .success else {
            abandoned = completion
            return .failure(InterpolatorError.timeout)
        }
        if let error = completion.error { return .failure(error) }
        return .success(outputs)
    }

    private static func makePool(_ attributes: [String: Any], minimumCount: Int) -> CVPixelBufferPool? {
        var attributes = attributes
        if attributes[kCVPixelBufferIOSurfacePropertiesKey as String] == nil {
            attributes[kCVPixelBufferIOSurfacePropertiesKey as String] = [String: Any]()
        }
        attributes[kCVPixelBufferMetalCompatibilityKey as String] = true
        var pool: CVPixelBufferPool?
        let poolAttributes = [kCVPixelBufferPoolMinimumBufferCountKey as String: minimumCount]
        CVPixelBufferPoolCreate(nil, poolAttributes as CFDictionary, attributes as CFDictionary, &pool)
        return pool
    }

    private static func buffer(from pool: CVPixelBufferPool) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        return buffer
    }
}

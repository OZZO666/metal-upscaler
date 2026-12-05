import AVFoundation
import Synchronization
import os

private let log = Logger(subsystem: "com.ozgurpolat.metalupscaler", category: "audio")

/// Plays an audio input (e.g. the capture card's audio) through the default
/// output, delayed so it stays in sync with the (interpolated) video.
///
/// Capture: AVCaptureSession + AVCaptureAudioDataOutput, converted by
/// AVFoundation to 48 kHz stereo Float32. Playback: AVAudioEngine pulling
/// from `AudioRingBuffer` in an AVAudioSourceNode. The ring buffer's fill
/// level *is* the added delay; the render callback keeps it near the target
/// by dropping or inserting a little audio when it drifts (this also absorbs
/// clock drift between the capture device and the output device).
final class AudioMonitor: NSObject, @unchecked Sendable {
    static let sampleRate = 48_000.0
    /// Never buffer less than this: capture delivers audio in ~10–20 ms chunks.
    private static let minimumBufferMs = 25.0
    /// Fill-level deviation tolerated before correcting.
    private static let toleranceMs = 5.0

    /// `smoothedFill` and `primed` belong to the render thread only. Other
    /// threads talk to it through the atomics: a reset request, the target,
    /// and a published fill level for logging.
    private final class RenderState: @unchecked Sendable {
        var smoothedFill: Double = 0
        var primed = false
        let resetRequested = Atomic<Bool>(false)
        let publishedFillFrames = Atomic<Int>(0)
        let targetFrames = Atomic<Int>(Int(AudioMonitor.sampleRate * AudioMonitor.minimumBufferMs / 1000))
    }

    let deviceID: String
    private let onError: @Sendable (String) -> Void
    private let ring = AudioRingBuffer(capacityFrames: Int(sampleRate * 2))
    private let renderState = RenderState()
    private let outputLatencyMicros = Atomic<Int>(0)

    private let sessionQueue = DispatchQueue(label: "metalupscaler.audio.session")
    private let captureQueue = DispatchQueue(label: "metalupscaler.audio.capture", qos: .userInteractive)
    private let session = AVCaptureSession()
    private let engine = AVAudioEngine()
    private var observers: [NSObjectProtocol] = []
    /// Capture queue only.
    fileprivate var captureLog = (peak: Float(0), frames: 0, last: CACurrentMediaTime())

    init(deviceID: String, onError: @escaping @Sendable (String) -> Void) {
        self.deviceID = deviceID
        self.onError = onError
        super.init()
    }

    /// Total added audio delay: buffered audio + output device latency.
    var delayMs: Double {
        Double(renderState.targetFrames.load(ordering: .relaxed)) / Self.sampleRate * 1000
            + Double(outputLatencyMicros.load(ordering: .relaxed)) / 1000
    }

    /// Aim for audio leaving the speakers as late as video reaches the screen.
    func setVideoLatency(milliseconds videoMs: Double) {
        let outputMs = Double(outputLatencyMicros.load(ordering: .relaxed)) / 1000
        let bufferMs = max(Self.minimumBufferMs, videoMs - outputMs)
        let frames = Int(bufferMs / 1000 * Self.sampleRate)
        // Ignore small changes so the delay doesn't wobble audibly.
        let current = renderState.targetFrames.load(ordering: .relaxed)
        if abs(frames - current) > Int(0.005 * Self.sampleRate) {
            renderState.targetFrames.store(frames, ordering: .relaxed)
        }
    }

    func start() async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            sessionQueue.async {
                do {
                    try self.startOnQueue()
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
                self.engine.stop()
                // Writer and reader are both stopped now.
                self.ring.clear()
                cont.resume()
            }
        }
    }

    // MARK: - Session queue

    private func startOnQueue() throws {
        guard let device = AVCaptureDevice(uniqueID: deviceID) else { throw FrameSourceError.deviceNotFound }
        let input = try AVCaptureDeviceInput(device: device)

        session.beginConfiguration()
        guard session.canAddInput(input) else {
            session.commitConfiguration()
            throw FrameSourceError.cannotAddInput
        }
        session.addInput(input)
        let output = AVCaptureAudioDataOutput()
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: Self.sampleRate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsNonInterleaved: true,
            AVLinearPCMIsBigEndianKey: false,
        ]
        output.setSampleBufferDelegate(self, queue: captureQueue)
        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            throw FrameSourceError.cannotAddOutput
        }
        session.addOutput(output)
        session.commitConfiguration()

        try startEngine()

        let onError = self.onError
        observers.append(NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil
        ) { note in
            let error = note.userInfo?[AVCaptureSessionErrorKey] as? Error
            onError(error?.localizedDescription ?? "Ses yakalama hata verdi.")
        })
        // Output device changed (headphones plugged in, etc.): restart the engine.
        observers.append(NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.sessionQueue.async {
                do { try self.startEngine() } catch { onError(error.localizedDescription) }
            }
        })

        session.startRunning()
        log.notice("audio started \(device.localizedName, privacy: .public) outputLatencyMs=\(Double(self.outputLatencyMicros.load(ordering: .relaxed)) / 1000)")
    }

    private func startEngine() throws {
        engine.stop()
        // Render thread is stopped here, so its state can be reset directly.
        renderState.primed = false
        renderState.smoothedFill = 0
        for node in engine.attachedNodes where node is AVAudioSourceNode {
            engine.detach(node)
        }
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: 2) else {
            throw FrameSourceError.cannotAddOutput
        }
        let node = AVAudioSourceNode(format: format, renderBlock: makeRenderBlock())
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
        engine.prepare()
        try engine.start()

        // Device latency + one IO buffer (~10 ms) as a conservative estimate.
        let outputLatency = engine.outputNode.presentationLatency + 0.010
        outputLatencyMicros.store(Int(outputLatency * 1_000_000), ordering: .relaxed)
        // The render thread is already running: let it drop the stale audio
        // and re-prime itself instead of touching its state from here.
        renderState.resetRequested.store(true, ordering: .releasing)
    }

    private func makeRenderBlock() -> AVAudioSourceNodeRenderBlock {
        let ring = self.ring
        let state = self.renderState
        let toleranceFrames = Self.toleranceMs / 1000 * Self.sampleRate

        return { isSilence, _, frameCount, bufferList in
            let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
            guard buffers.count >= 2,
                  let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                  let right = buffers[1].mData?.assumingMemoryBound(to: Float.self) else {
                return noErr
            }
            let count = Int(frameCount)
            if state.resetRequested.exchange(false, ordering: .acquiring) {
                ring.clear()
                state.primed = false
            }
            let target = Double(state.targetFrames.load(ordering: .relaxed))
            let buffered = Double(ring.bufferedFrames)

            // Start (or restart after an underrun) only once the delay is filled.
            if !state.primed {
                guard buffered >= target else {
                    for i in 0..<count { left[i] = 0; right[i] = 0 }
                    isSilence.pointee = true
                    return noErr
                }
                state.primed = true
                state.smoothedFill = buffered
            }

            state.smoothedFill = state.smoothedFill * 0.95 + buffered * 0.05
            if state.smoothedFill > target + toleranceFrames {
                // Too much delay (target shrank or capture clock is fast): drop audio.
                ring.skip(Int(state.smoothedFill - target))
                state.smoothedFill = target
            } else if state.smoothedFill < target - toleranceFrames {
                // Too little delay: pause output until the buffer refills.
                state.primed = false
            }

            state.publishedFillFrames.store(Int(state.smoothedFill), ordering: .relaxed)
            let copied = ring.read(left: left, right: right, count: count)
            if copied == 0 { isSilence.pointee = true }
            if copied < count { state.primed = false }
            return noErr
        }
    }
}

extension AudioMonitor {
    /// Capture queue only: logs a 5-second summary (peak level, buffered ms).
    fileprivate func logLevelIfNeeded(peak: Float, frames: Int) {
        captureLog.peak = max(captureLog.peak, peak)
        captureLog.frames += frames
        let now = CACurrentMediaTime()
        guard now - captureLog.last >= 5 else { return }
        let bufferedMs = Double(renderState.publishedFillFrames.load(ordering: .relaxed)) / Self.sampleRate * 1000
        log.notice("audio 5s: frames=\(self.captureLog.frames) peak=\(self.captureLog.peak) bufferedMs=\(bufferedMs) delayMs=\(self.delayMs)")
        captureLog = (0, 0, now)
    }
}

extension AudioMonitor: AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        let frames = sampleBuffer.numSamples
        guard frames > 0 else { return }
        try? sampleBuffer.withAudioBufferList { buffers, _ in
            guard let left = buffers.first?.mData?.assumingMemoryBound(to: Float.self) else { return }
            let right = buffers.count > 1
                ? buffers[1].mData?.assumingMemoryBound(to: Float.self) ?? left
                : left
            ring.write(left: left, right: right, count: frames)
            var peak: Float = 0
            for i in 0..<frames { peak = max(peak, abs(left[i]), abs(right[i])) }
            logLevelIfNeeded(peak: peak, frames: frames)
        }
    }
}

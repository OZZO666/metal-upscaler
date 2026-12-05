import AppKit
import AVFoundation
import Observation
import os

/// UI state and source orchestration. All state lives on the main actor;
/// capture and rendering run on their own queues and only share the
/// `Sendable` mailbox / stats objects.
@MainActor
@Observable
final class AppModel {
    let catalog = DeviceCatalog()
    let screens = ScreenCatalog()
    let mailbox = FrameMailbox()
    let stats = StatsCollector()
    let interpolator: FrameInterpolator

    private(set) var selection: SourceSelection?
    private(set) var activeFormat: CaptureFormatOption?
    private(set) var statusMessage: String?
    private(set) var statsSnapshot = StatsSnapshot()
    private(set) var interpolationState: InterpolationState = .off
    /// Refresh rate of the screen the video window is currently on.
    private(set) var displayRefreshRate = 0

    var frameGenerationEnabled: Bool {
        didSet {
            settings.frameGenerationEnabled = frameGenerationEnabled
            interpolator.setEnabled(frameGenerationEnabled)
        }
    }
    /// 2x or 4x; may be lowered at runtime (see `MultiplierLimit`).
    var frameMultiplier: Int {
        didSet {
            settings.frameMultiplier = frameMultiplier
            interpolator.setMultiplier(frameMultiplier)
        }
    }
    var showStats: Bool {
        didSet { settings.showStats = showStats; updateStatsPolling() }
    }
    var hideCursor: Bool {
        didSet { settings.hideCursor = hideCursor }
    }
    var audioEnabled: Bool {
        didSet {
            settings.audioEnabled = audioEnabled
            restartAudio()
        }
    }
    private(set) var audioDeviceID: String?
    private(set) var audioStatus = "Off"
    /// Delay currently added to the audio (buffer + output latency).
    private(set) var audioDelayMs = 0.0
    /// Video pipeline latency, rounded: enter as OBS "Sync Offset" when OBS
    /// takes the capture card's audio directly instead of Metal Upscaler's.
    private(set) var obsOffsetMs = 0

    let frameGenerationSupported = FrameInterpolator.isSupported

    var frameGenerationStatus: String {
        if !frameGenerationSupported { return "Not supported" }
        if !frameGenerationEnabled { return "Off" }
        switch interpolationState {
        case .off, .waitingForSource: return "On — waiting for source"
        case .preparing: return "Preparing…"
        case .active(let input, let output, _, let limit):
            let base = "Active — \(input) → \(output) FPS"
            switch limit {
            case nil: return base
            case .display(let hz)?: return base + " (\(frameMultiplier)x selected; display is \(hz) Hz)"
            case .performance?: return base + " (\(frameMultiplier)x selected; processing too slow)"
            }
        case .sourceTooFast(let input): return "Idle — source is already \(input) FPS"
        case .unsupported: return "Not supported"
        case .failed(let message): return "Error (\(message)) — passthrough"
        }
    }

    func displayRefreshRateChanged(_ rate: Int) {
        guard rate != displayRefreshRate else { return }
        displayRefreshRate = rate
        interpolator.setMaxOutputFPS(Double(rate))
        Self.log.notice("window screen refresh rate: \(rate) Hz")
    }

    /// The interpolator turns itself off after an error; this re-arms it.
    func toggleFrameGeneration() {
        if case .failed = interpolationState, frameGenerationEnabled {
            interpolator.setEnabled(true)
        } else {
            frameGenerationEnabled.toggle()
        }
    }

    @ObservationIgnored private let settings = AppSettings()
    private static let log = Logger(subsystem: "com.ozgurpolat.metalupscaler", category: "model")
    @ObservationIgnored private var activeSource: (any FrameSource)?
    @ObservationIgnored private var activeSourceName: String?
    @ObservationIgnored private var switchTask: Task<Void, Never>?
    @ObservationIgnored private var switchGeneration = 0
    @ObservationIgnored private var statsTask: Task<Void, Never>?
    @ObservationIgnored private var audioMonitor: AudioMonitor?
    @ObservationIgnored private var audioSwitchTask: Task<Void, Never>?
    @ObservationIgnored private var audioSyncTask: Task<Void, Never>?
    @ObservationIgnored private var smoothedVideoLatency = 0.0
    /// Times of automatic restarts after capture errors (to avoid restart loops).
    @ObservationIgnored private var recoveryTimes: [Date] = []

    init() {
        let mailbox = mailbox
        interpolator = FrameInterpolator(output: { mailbox.push($0) }, stats: stats)
        frameGenerationEnabled = settings.frameGenerationEnabled
        frameMultiplier = FrameInterpolator.supportedMultipliers.contains(settings.frameMultiplier)
            ? settings.frameMultiplier : 2
        showStats = settings.showStats
        hideCursor = settings.hideCursor
        audioEnabled = settings.audioEnabled
        audioDeviceID = settings.audioDeviceID
        selection = settings.source

        catalog.onDeviceConnected = { [weak self] id in self?.deviceConnected(id) }
        catalog.onDeviceDisconnected = { [weak self] id in self?.deviceDisconnected(id) }

        interpolator.setStateHandler { [weak self] state in
            Task { @MainActor in self?.interpolationState = state }
        }
        interpolator.setMaxOutputFPS(Double(NSScreen.main?.maximumFramesPerSecond ?? 60))
        interpolator.setMultiplier(frameMultiplier)
        interpolator.setEnabled(frameGenerationEnabled)

        restartSource()
        updateStatsPolling()
        restartAudio()
        startAudioSync()
    }

    // MARK: - Menu data

    var devices: [CaptureDeviceInfo] { catalog.devices }

    var selectedDevice: CaptureDeviceInfo? {
        guard case .device(let id)? = selection else { return nil }
        return catalog.device(withID: id)
    }

    // MARK: - Menu actions

    func selectDevice(_ id: String) {
        if audioDeviceID == nil, let match = catalog.matchingAudioDevice(forVideoDeviceID: id) {
            audioDeviceID = match.id
            settings.audioDeviceID = match.id
            restartAudio()
        }
        select(.device(id: id))
    }

    func selectWindow(_ window: ScreenWindowInfo) {
        settings.windowMatch = (window.bundleID, window.title)
        select(.window(id: window.id))
    }

    func selectDisplay(_ display: ScreenDisplayInfo) {
        select(.display(id: display.id))
    }

    func selectFormat(_ option: CaptureFormatOption) {
        guard let device = selectedDevice, option != activeFormat else { return }
        var map = settings.formatByDevice
        map[device.id] = option.id
        settings.formatByDevice = map
        restartSource()
    }

    func refreshSources() {
        catalog.reload()
        Task {
            await screens.refresh()
            if activeSource == nil, selection != nil { restartSource() }
        }
    }

    private func select(_ newSelection: SourceSelection) {
        guard selection != newSelection || activeSource == nil else { return }
        selection = newSelection
        settings.source = newSelection
        restartSource()
    }

    // MARK: - Source lifecycle

    private func makeSink() -> FrameSink {
        let interpolator = interpolator, stats = stats
        return { frame in
            stats.recordInput(width: frame.width, height: frame.height)
            interpolator.submit(frame)
        }
    }

    private func makeEventHandler(for selection: SourceSelection) -> FrameSourceEventHandler {
        { [weak self] event in
            Task { @MainActor in self?.handle(event, for: selection) }
        }
    }

    /// Stops whatever is running and starts the current selection. Switches
    /// are chained so quick successive menu clicks never overlap, and a
    /// newer switch supersedes an older one that has not started yet.
    private func restartSource() {
        let previousSwitch = switchTask
        let oldSource = activeSource
        activeSource = nil
        activeSourceName = nil
        activeFormat = nil
        switchGeneration += 1
        let generation = switchGeneration
        interpolator.reset()

        switchTask = Task {
            await previousSwitch?.value
            await oldSource?.stop()
            mailbox.clear()
            stats.reset()
            guard generation == switchGeneration else { return }

            guard let source = await makeSource(), generation == switchGeneration else { return }
            activeSource = source
            statusMessage = nil
            do {
                try await source.start()
            } catch {
                guard activeSource === source else { return }
                activeSource = nil
                activeSourceName = nil
                mailbox.clear()
                statusMessage = error.localizedDescription
                if case FrameSourceError.screenPermissionDenied = error {
                    PermissionAlert.showScreenRecordingDenied()
                }
            }
        }
    }

    /// Builds a source for `selection`, or sets `statusMessage` and returns nil.
    private func makeSource() async -> (any FrameSource)? {
        switch selection {
        case nil:
            statusMessage = "Choose a source from the Input menu."
            return nil

        case .device(let id)?:
            guard let info = catalog.device(withID: id) else {
                statusMessage = "The selected device is not connected. It will start automatically when plugged in."
                return nil
            }
            guard await Self.ensureCameraAccess() else {
                statusMessage = "No camera permission."
                PermissionAlert.showCameraDenied()
                return nil
            }
            let format = resolveFormat(for: info)
            activeFormat = format
            activeSourceName = info.name
            return DeviceFrameSource(deviceID: id, format: format, sink: makeSink(),
                                     onEvent: makeEventHandler(for: .device(id: id)))

        case .window(let id)?:
            guard await ensureScreenAccess() else { return nil }
            if !screens.isLoaded || screens.window(withID: id) == nil { await screens.refresh() }
            var window = screens.window(withID: id)
            if window == nil, let match = settings.windowMatch {
                // Window IDs change between launches: re-find by app + title.
                window = screens.window(matchingBundleID: match.bundleID, title: match.title)
                if let window {
                    selection = .window(id: window.id)
                    settings.source = selection
                }
            }
            guard let window else {
                statusMessage = "Window not found. Choose it again from Input > Windows."
                return nil
            }
            activeSourceName = window.menuTitle
            return ScreenFrameSource(target: .window(window.id), fps: 60, sink: makeSink(),
                                     onEvent: makeEventHandler(for: .window(id: window.id)))

        case .display(let id)?:
            guard await ensureScreenAccess() else { return nil }
            if !screens.isLoaded { await screens.refresh() }
            guard let display = screens.display(withID: id) else {
                statusMessage = "Display not found. Choose it again from Input > Displays."
                return nil
            }
            activeSourceName = display.name
            return ScreenFrameSource(target: .display(id), fps: ScreenCatalog.refreshRate(for: id),
                                     sink: makeSink(), onEvent: makeEventHandler(for: .display(id: id)))
        }
    }

    private func resolveFormat(for device: CaptureDeviceInfo) -> CaptureFormatOption? {
        if let saved = settings.formatByDevice[device.id],
           let match = device.formats.first(where: { $0.id == saved }) {
            return match
        }
        return DeviceFormats.defaultOption(from: device.formats)
    }

    private func deviceConnected(_ id: String) {
        if id == audioDeviceID, audioEnabled, audioMonitor == nil {
            restartAudio()
        }
        if selection == .device(id: id), activeSource == nil {
            restartSource()
        }
    }

    private func deviceDisconnected(_ id: String) {
        if id == audioDeviceID, audioMonitor != nil {
            restartAudio() // device is gone, so this only stops it
        }
        guard selection == .device(id: id), activeSource != nil else { return }
        let name = activeSourceName ?? "Device"
        teardownActiveSource(message: "“\(name)” was disconnected. It will resume automatically when plugged back in.")
    }

    /// Stops the running source after it died on its own; shows black + message.
    private func teardownActiveSource(message: String) {
        let old = activeSource
        activeSource = nil
        activeSourceName = nil
        let previousSwitch = switchTask
        switchTask = Task {
            await previousSwitch?.value
            await old?.stop()
            mailbox.clear()
        }
        mailbox.clear()
        statusMessage = message
    }

    private func handle(_ event: FrameSourceEvent, for source: SourceSelection) {
        guard selection == source, activeSource != nil else { return }
        switch event {
        case .interrupted(let message):
            if case .device(let id) = source, catalog.device(withID: id) == nil {
                return // Unplugged: deviceDisconnected owns this case.
            }
            if case .device = source {
                recoverDevice(after: message, selection: source)
                return
            }
            // Screen sources are dead once stopped: tear down and show black.
            teardownActiveSource(message: message)
        }
    }

    /// A capture card that reports a runtime error usually stops delivering
    /// frames. Restart it a few times; after that, leave the message up.
    private func recoverDevice(after message: String, selection source: SourceSelection) {
        let now = Date()
        recoveryTimes.removeAll { now.timeIntervalSince($0) > 60 }
        guard recoveryTimes.count < 3 else {
            Self.log.error("capture error, giving up after repeated restarts: \(message, privacy: .public)")
            teardownActiveSource(message: "\(message) Try again with Input > Refresh List (⌘R).")
            return
        }
        recoveryTimes.append(now)
        Self.log.notice("capture error, restarting: \(message, privacy: .public)")
        mailbox.clear()
        statusMessage = "\(message) Restarting…"
        Task {
            try? await Task.sleep(for: .seconds(1))
            guard selection == source else { return }
            restartSource()
        }
    }

    nonisolated private static func ensureCameraAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: true
        case .notDetermined: await AVCaptureDevice.requestAccess(for: .video)
        default: false
        }
    }

    private func ensureScreenAccess() async -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        statusMessage = "Screen recording permission required."
        screens.requestPermission()
        return false
    }

    // MARK: - Stats

    private func updateStatsPolling() {
        statsTask?.cancel()
        guard showStats else { return }
        statsTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                self.statsSnapshot = self.stats.snapshot()
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    // MARK: - Audio (Milestone 4)

    var audioDevices: [AudioDeviceInfo] { catalog.audioDevices }

    func selectAudioDevice(_ id: String) {
        audioDeviceID = id
        settings.audioDeviceID = id
        if audioEnabled { restartAudio() } else { audioEnabled = true }
    }

    /// Stops the running monitor (if any) and starts one for the current
    /// settings. Chained like video switches so they never overlap.
    private func restartAudio() {
        let previous = audioSwitchTask
        let old = audioMonitor
        audioMonitor = nil
        audioDelayMs = 0

        guard audioEnabled else {
            audioStatus = "Off"
            audioSwitchTask = Task { await previous?.value; await old?.stop() }
            return
        }
        guard let id = audioDeviceID, let device = catalog.audioDevice(withID: id) else {
            audioStatus = audioDeviceID == nil ? "Choose an audio input" : "Audio input not connected"
            audioSwitchTask = Task { await previous?.value; await old?.stop() }
            return
        }

        let monitor = AudioMonitor(deviceID: id, onError: { [weak self] message in
            Task { @MainActor in
                guard let self, self.audioMonitor?.deviceID == id else { return }
                self.audioStatus = "Error: \(message)"
            }
        })
        audioMonitor = monitor
        audioStatus = "Starting…"
        audioSwitchTask = Task {
            await previous?.value
            await old?.stop()
            guard audioMonitor === monitor else { return }
            guard await Self.ensureMicrophoneAccess() else {
                audioMonitor = nil
                audioStatus = "No microphone permission"
                PermissionAlert.showMicrophoneDenied()
                return
            }
            do {
                try await monitor.start()
                guard audioMonitor === monitor else { await monitor.stop(); return }
                monitor.setVideoLatency(milliseconds: smoothedVideoLatency)
                audioStatus = "Listening — \(device.name)"
            } catch {
                if audioMonitor === monitor { audioMonitor = nil }
                audioStatus = "Error: \(error.localizedDescription)"
            }
        }
    }

    /// Once a second: feed the measured video latency to the audio delay and
    /// publish the OBS offset.
    private func startAudioSync() {
        audioSyncTask?.cancel()
        audioSyncTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self else { return }
                let snapshot = self.stats.snapshot()
                guard snapshot.outputFPS > 0, snapshot.latencyMs > 0 else { continue }
                self.smoothedVideoLatency = self.smoothedVideoLatency == 0
                    ? snapshot.latencyMs
                    : self.smoothedVideoLatency * 0.8 + snapshot.latencyMs * 0.2
                let rounded = Int((self.smoothedVideoLatency / 5).rounded()) * 5
                if rounded != self.obsOffsetMs { self.obsOffsetMs = rounded }
                if let monitor = self.audioMonitor {
                    monitor.setVideoLatency(milliseconds: self.smoothedVideoLatency)
                    self.audioDelayMs = monitor.delayMs
                }
            }
        }
    }

    nonisolated private static func ensureMicrophoneAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: true
        case .notDetermined: await AVCaptureDevice.requestAccess(for: .audio)
        default: false
        }
    }
}

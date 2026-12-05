import AppKit
import QuartzCore
import SwiftUI

/// SwiftUI wrapper around the Metal-backed video view.
struct MetalVideoView: NSViewRepresentable {
    let mailbox: FrameMailbox
    let stats: StatsCollector
    let hideCursorWhenIdle: Bool
    /// Called with the refresh rate of the screen the window is on, whenever it changes.
    let onRefreshRateChange: (Int) -> Void

    func makeNSView(context: Context) -> MetalVideoNSView {
        MetalVideoNSView(mailbox: mailbox, stats: stats)
    }

    func updateNSView(_ view: MetalVideoNSView, context: Context) {
        view.hideCursorWhenIdle = hideCursorWhenIdle
        view.onRefreshRateChange = onRefreshRateChange
    }
}

/// Layer-hosting view that pulls frames from the mailbox on every display
/// refresh (NSView display link, synced to the screen the window is on).
final class MetalVideoNSView: NSView {
    var hideCursorWhenIdle = false {
        didSet { if !hideCursorWhenIdle { cursorTask?.cancel() } }
    }

    private let mailbox: FrameMailbox
    private let stats: StatsCollector
    private let renderer: MetalRenderer?
    private var displayLink: CADisplayLink?
    private var lastFrame: VideoFrame?
    private var needsRedraw = true
    private var cursorTask: Task<Void, Never>?
    private var screenObserver: NSObjectProtocol?
    private var reportedRefreshRate = 0
    var onRefreshRateChange: ((Int) -> Void)? {
        didSet { reportedRefreshRate = 0; reportRefreshRate() }
    }

    private var metalLayer: CAMetalLayer? { layer as? CAMetalLayer }

    init(mailbox: FrameMailbox, stats: StatsCollector) {
        self.mailbox = mailbox
        self.stats = stats
        self.renderer = MetalRenderer()
        super.init(frame: .zero)
        wantsLayer = true
        layerContentsRedrawPolicy = .never
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func makeBackingLayer() -> CALayer {
        let layer = CAMetalLayer()
        layer.device = renderer?.device
        layer.pixelFormat = .bgra8Unorm
        layer.framebufferOnly = true
        layer.isOpaque = true
        layer.backgroundColor = NSColor.black.cgColor
        layer.displaySyncEnabled = true
        layer.maximumDrawableCount = 3
        return layer
    }

    override var isOpaque: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    // MARK: - Lifecycle

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        displayLink?.invalidate()
        displayLink = nil
        if let screenObserver { NotificationCenter.default.removeObserver(screenObserver) }
        screenObserver = nil
        guard let window else { return }
        // The display link follows the window's screen by itself; the
        // interpolator also needs to know that screen's refresh rate.
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeScreenNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.reportRefreshRate() }
        }
        reportRefreshRate()
        let link = displayLink(target: self, selector: #selector(step(_:)))
        // .common keeps rendering while a menu is open (event-tracking mode).
        link.add(to: .main, forMode: .common)
        displayLink = link
        updateDrawableSize()
    }

    override func layout() {
        super.layout()
        updateDrawableSize()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        updateDrawableSize()
    }

    private func reportRefreshRate() {
        guard let rate = window?.screen?.maximumFramesPerSecond, rate > 0,
              rate != reportedRefreshRate else { return }
        reportedRefreshRate = rate
        onRefreshRateChange?(rate)
    }

    private func updateDrawableSize() {
        guard let metalLayer else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        metalLayer.contentsScale = scale
        let size = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        if size.width > 0, size.height > 0, metalLayer.drawableSize != size {
            metalLayer.drawableSize = size
            needsRedraw = true
        }
    }

    // MARK: - Render loop

    @objc private func step(_ link: CADisplayLink) {
        guard let renderer, let metalLayer else { return }

        if mailbox.consumeClearRequest() {
            lastFrame = nil
            renderer.flushTextureCache()
            needsRedraw = true
        }

        let frame = mailbox.take(forTargetTime: link.targetTimestamp,
                                 refreshPeriod: link.targetTimestamp - link.timestamp)
        if let frame {
            lastFrame = frame
        } else if !needsRedraw {
            return // Nothing new: the layer keeps showing the last drawable.
        }
        needsRedraw = false

        // Only new frames count toward output FPS / latency (not resize redraws).
        var onPresented: (@Sendable (CFTimeInterval) -> Void)?
        if let arrival = frame?.arrivalTime {
            let stats = self.stats
            onPresented = { presented in
                stats.recordPresented(presentedTime: presented, arrivalTime: arrival)
            }
        }
        renderer.render(lastFrame, to: metalLayer, onPresented: onPresented)
    }

    // MARK: - Cursor auto-hide

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero,
                                       options: [.mouseMoved, .activeAlways, .inVisibleRect],
                                       owner: self))
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        scheduleCursorHide()
    }

    private func scheduleCursorHide() {
        cursorTask?.cancel()
        guard hideCursorWhenIdle else { return }
        cursorTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, let self, self.hideCursorWhenIdle,
                  self.window?.styleMask.contains(.fullScreen) == true else { return }
            NSCursor.setHiddenUntilMouseMoves(true)
        }
    }
}

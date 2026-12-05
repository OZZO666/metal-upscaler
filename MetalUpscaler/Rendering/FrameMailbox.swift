import QuartzCore
import Synchronization

/// Thread-safe hand-off between the capture/processing queues and the
/// display-link render loop. Bounded so latency can never build up.
final class FrameMailbox: Sendable {
    private struct State {
        var frames: [VideoFrame] = []
        var clearRequested = false
    }

    let capacity: Int
    private let state = Mutex(State())

    init(capacity: Int = 6) {
        self.capacity = capacity
    }

    func push(_ frame: VideoFrame) {
        state.withLock {
            $0.frames.append(frame)
            if $0.frames.count > capacity {
                $0.frames.removeFirst($0.frames.count - capacity)
            }
        }
    }

    /// Picks the frame to show at the vsync whose on-glass time is `targetTime`.
    ///
    /// - Passthrough frames (`notBefore == nil`): newest wins, older ones are
    ///   dropped — lowest latency.
    /// - Paced frames (frame generation): strictly one per vsync, in order,
    ///   and only once their `notBefore` time has come, so real and
    ///   interpolated frames end up evenly spaced. If we fell behind (a missed
    ///   vsync), overdue frames are skipped instead of piling up latency.
    /// `refreshPeriod` is the vsync interval; a frame counts as overdue once
    /// the next one is due half a refresh before the target time.
    func take(forTargetTime targetTime: CFTimeInterval, refreshPeriod: CFTimeInterval = 1.0 / 60) -> VideoFrame? {
        let tolerance = 0.002
        let skipMargin = min(max(refreshPeriod, 1.0 / 240), 1.0 / 30) / 2
        return state.withLock { s in
            guard let first = s.frames.first else { return nil }

            guard let firstDue = first.notBefore else {
                let index = s.frames.lastIndex { ($0.notBefore ?? 0) <= targetTime + tolerance } ?? 0
                let frame = s.frames[index]
                s.frames.removeFirst(index + 1)
                return frame
            }

            guard firstDue <= targetTime + tolerance else { return nil }
            while s.frames.count > 1, let nextDue = s.frames[1].notBefore, nextDue <= targetTime - skipMargin {
                s.frames.removeFirst()
            }
            return s.frames.removeFirst()
        }
    }

    var count: Int { state.withLock { $0.frames.count } }

    /// Drops queued frames and asks the renderer to paint black.
    func clear() {
        state.withLock {
            $0.frames.removeAll()
            $0.clearRequested = true
        }
    }

    func consumeClearRequest() -> Bool {
        state.withLock {
            defer { $0.clearRequested = false }
            return $0.clearRequested
        }
    }
}

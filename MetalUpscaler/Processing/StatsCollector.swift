import QuartzCore
import Synchronization

struct StatsSnapshot: Sendable, Equatable {
    var inputFPS: Double = 0
    var outputFPS: Double = 0
    var interpolationMs: Double = 0
    var latencyMs: Double = 0
    var width: Int = 0
    var height: Int = 0
}

/// Lock-protected counters written from capture / render threads and read
/// periodically by the UI. Every series covers the last second, so averages
/// react to mode changes (e.g. frame generation on/off) within a second.
final class StatsCollector: Sendable {
    private struct State {
        var inputTimes: [CFTimeInterval] = []
        var outputTimes: [CFTimeInterval] = []
        var latencies: [(time: CFTimeInterval, ms: Double)] = []
        var interpolationTimes: [(time: CFTimeInterval, ms: Double)] = []
        var width = 0
        var height = 0

        /// Drops samples older than the window. Called on every write, so the
        /// arrays stay small even when nobody reads snapshots.
        mutating func prune(now: CFTimeInterval) {
            let cutoff = now - StatsCollector.window
            Self.dropOld(&inputTimes, before: cutoff) { $0 }
            Self.dropOld(&outputTimes, before: cutoff) { $0 }
            Self.dropOld(&latencies, before: cutoff) { $0.time }
            Self.dropOld(&interpolationTimes, before: cutoff) { $0.time }
        }

        private static func dropOld<T>(_ array: inout [T], before cutoff: CFTimeInterval,
                                       time: (T) -> CFTimeInterval) {
            let stale = array.prefix { time($0) < cutoff }.count
            if stale > 0 { array.removeFirst(stale) }
        }
    }

    private let state = Mutex(State())
    fileprivate static let window: CFTimeInterval = 1.0

    func recordInput(width: Int, height: Int) {
        let now = CACurrentMediaTime()
        state.withLock {
            $0.prune(now: now)
            $0.inputTimes.append(now)
            $0.width = width
            $0.height = height
        }
    }

    /// `presentedTime` and `arrivalTime` are both in `CACurrentMediaTime` base.
    func recordPresented(presentedTime: CFTimeInterval, arrivalTime: CFTimeInterval) {
        state.withLock {
            $0.prune(now: presentedTime)
            $0.outputTimes.append(presentedTime)
            let latency = (presentedTime - arrivalTime) * 1000
            if latency > 0, latency < 1000 {
                $0.latencies.append((presentedTime, latency))
            }
        }
    }

    func recordInterpolation(milliseconds: Double) {
        let now = CACurrentMediaTime()
        state.withLock {
            $0.prune(now: now)
            $0.interpolationTimes.append((now, milliseconds))
        }
    }

    func reset() {
        state.withLock { $0 = State() }
    }

    func snapshot() -> StatsSnapshot {
        let now = CACurrentMediaTime()
        return state.withLock { s in
            s.prune(now: now)
            func avg(_ v: [(time: CFTimeInterval, ms: Double)]) -> Double {
                v.isEmpty ? 0 : v.reduce(0) { $0 + $1.ms } / Double(v.count)
            }
            return StatsSnapshot(
                inputFPS: Self.rate(s.inputTimes),
                outputFPS: Self.rate(s.outputTimes),
                interpolationMs: avg(s.interpolationTimes),
                latencyMs: avg(s.latencies),
                width: s.width,
                height: s.height)
        }
    }

    private static func rate(_ times: [CFTimeInterval]) -> Double {
        guard times.count > 1, let first = times.first, let last = times.last, last > first else { return 0 }
        return Double(times.count - 1) / (last - first)
    }
}

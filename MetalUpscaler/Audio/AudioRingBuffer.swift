import Synchronization

/// Single-producer / single-consumer stereo Float32 ring buffer.
///
/// The capture queue writes, the real-time audio render thread reads. Only
/// atomics are used on the read path (no locks, no allocation), as required
/// on the audio thread. Positions are absolute frame counters, so
/// `written - read` is always the buffered amount.
final class AudioRingBuffer: @unchecked Sendable {
    static let channels = 2

    let capacity: Int
    private let storage: UnsafeMutablePointer<Float>
    private let written = Atomic<Int>(0)
    private let read = Atomic<Int>(0)

    init(capacityFrames: Int) {
        capacity = capacityFrames
        storage = .allocate(capacity: capacityFrames * Self.channels)
        storage.initialize(repeating: 0, count: capacityFrames * Self.channels)
    }

    deinit {
        storage.deallocate()
    }

    var bufferedFrames: Int {
        written.load(ordering: .acquiring) - read.load(ordering: .acquiring)
    }

    /// Writer side. `left`/`right` hold `count` deinterleaved samples.
    func write(left: UnsafePointer<Float>, right: UnsafePointer<Float>, count: Int) {
        let start = written.load(ordering: .relaxed)
        // Only the reader may move `read`. If the reader stalled and the
        // buffer is full, drop the incoming audio instead; the reader trims
        // the excess delay itself once it runs again.
        let free = capacity - (start - read.load(ordering: .acquiring))
        let count = min(count, max(0, free))
        guard count > 0 else { return }
        for i in 0..<count {
            let slot = ((start + i) % capacity) * Self.channels
            storage[slot] = left[i]
            storage[slot + 1] = right[i]
        }
        written.store(start + count, ordering: .releasing)
    }

    /// Reader side (real-time safe). Copies up to `count` frames; the rest is
    /// silence. Returns the number of real frames copied.
    @discardableResult
    func read(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, count: Int) -> Int {
        let start = read.load(ordering: .relaxed)
        let available = max(0, min(count, written.load(ordering: .acquiring) - start))
        for i in 0..<available {
            let slot = ((start + i) % capacity) * Self.channels
            left[i] = storage[slot]
            right[i] = storage[slot + 1]
        }
        for i in available..<count {
            left[i] = 0
            right[i] = 0
        }
        read.store(start + available, ordering: .releasing)
        return available
    }

    /// Reader side: drops `frames` of buffered audio (to shorten the delay).
    func skip(_ frames: Int) {
        let start = read.load(ordering: .relaxed)
        let available = written.load(ordering: .acquiring) - start
        read.store(start + max(0, min(frames, available)), ordering: .releasing)
    }

    /// Reader side (or while no reader/writer is running): drops everything buffered.
    func clear() {
        read.store(written.load(ordering: .acquiring), ordering: .releasing)
    }
}

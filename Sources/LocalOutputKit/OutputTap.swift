import Foundation

/// Diagnostics: records what a `LocalOutputSink` renders (left channel, after resampling and
/// re-lock fades, before the volume gain) together with the host time each IO buffer is
/// consumed and becomes audible. Lets a probe measure the delivered timing end to end without
/// listening. Preallocated; the IO thread stops recording when it is full.
public final class OutputTap: @unchecked Sendable {
    public struct Block: Sendable {
        /// Index of this block's first sample in `samples()`.
        public var firstSample: Int
        public var frames: Int
        /// Host seconds at which the device consumes the block's first frame.
        public var outputHostTime: Double
        /// Host seconds at which the block's first frame is audible (output time + presentation latency).
        public var audibleHostTime: Double
        /// Device frames per host second used for this block.
        public var framesPerSecond: Double
    }

    public let capacityFrames: Int
    public let blockCapacity: Int
    private let sampleStore: UnsafeMutablePointer<Float>
    private let blockStore: UnsafeMutablePointer<Block>
    private var sampleCount = 0
    private var blockCount = 0

    public init(seconds: Double, sampleRate: Double) {
        capacityFrames = Int(seconds * sampleRate)
        blockCapacity = max(64, capacityFrames / 16)
        sampleStore = .allocate(capacity: capacityFrames)
        blockStore = .allocate(capacity: blockCapacity)
    }

    deinit {
        sampleStore.deallocate()
        blockStore.deallocate()
    }

    /// IO thread.
    func record(_ left: UnsafePointer<Float>, frames: Int, outputHostTime: Double, audibleHostTime: Double, framesPerSecond: Double) {
        guard sampleCount + frames <= capacityFrames, blockCount < blockCapacity else { return }
        (sampleStore + sampleCount).update(from: left, count: frames)
        blockStore[blockCount] = Block(firstSample: sampleCount, frames: frames, outputHostTime: outputHostTime,
                                       audibleHostTime: audibleHostTime, framesPerSecond: framesPerSecond)
        sampleCount += frames
        blockCount += 1
    }

    public var isFull: Bool { sampleCount >= capacityFrames - 16_384 || blockCount >= blockCapacity }

    /// Call after the sink stopped.
    public func samples() -> [Float] { Array(UnsafeBufferPointer(start: sampleStore, count: sampleCount)) }
    public func blocks() -> [Block] { Array(UnsafeBufferPointer(start: blockStore, count: blockCount)) }

    /// Audible host time of recorded sample `index` (nil if outside the recording).
    public func audibleTime(ofSample index: Double, blocks: [Block]) -> Double? {
        var lo = 0, hi = blocks.count - 1
        while lo <= hi {
            let mid = (lo + hi) / 2
            let b = blocks[mid]
            if index < Double(b.firstSample) { hi = mid - 1 }
            else if index >= Double(b.firstSample + b.frames) { lo = mid + 1 }
            else { return b.audibleHostTime + (index - Double(b.firstSample)) / b.framesPerSecond }
        }
        return nil
    }
}

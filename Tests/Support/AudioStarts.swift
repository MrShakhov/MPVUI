#if os(macOS)
import AVFoundation
import Foundation
import ObjectiveC

/// Tells when the audio clock starts, at a host time or by itself, and can make such a start take longer, as a slow
/// output would. From `record()` until `end()`.
enum AudioStarts {

    private typealias SetRate = @convention(c) (AVSampleBufferRenderSynchronizer, Selector, Float, CMTime, CMTime) -> Void

    private typealias SetRateByItself = @convention(c) (AVSampleBufferRenderSynchronizer, Selector, Float, CMTime) -> Void

    private static let lock = NSLock()
    private nonisolated(unsafe) static var delay = 0.0
    private nonisolated(unsafe) static var recorded: Double?
    private nonisolated(unsafe) static var begunClock: (synchronizer: AVSampleBufferRenderSynchronizer, time: CMTime)?
    private nonisolated(unsafe) static var held: (() -> Void)?
    private nonisolated(unsafe) static var holds = 0

    /// Replaces the method once for the process.
    private static let install: Void = {
        let selector = NSSelectorFromString("setRate:time:atHostTime:")
        let method = class_getInstanceMethod(AVSampleBufferRenderSynchronizer.self, selector)!
        let setRate = unsafeBitCast(method_getImplementation(method), to: SetRate.self)
        let block: @convention(block) (AVSampleBufferRenderSynchronizer, Float, CMTime, CMTime) -> Void = {
            Thread.sleep(forTimeInterval: lock.withLock { delay })
            setRate($0, selector, $1, $2, $3)
            let start = $3.seconds
            guard start.isFinite else { return }

            lock.withLock {
                recorded = start
                begunClock = nil
            }
        }
        method_setImplementation(method, imp_implementationWithBlock(block))

        let byItself = NSSelectorFromString("setRate:time:")
        let byItselfMethod = class_getInstanceMethod(AVSampleBufferRenderSynchronizer.self, byItself)!
        let begin = unsafeBitCast(method_getImplementation(byItselfMethod), to: SetRateByItself.self)
        let beginBlock: @convention(block) (AVSampleBufferRenderSynchronizer, Float, CMTime) -> Void = { synchronizer, rate, time in
            let isHeld = lock.withLock {
                begunClock = rate > 0 ? (synchronizer, time) : nil
                held = nil
                guard rate > 0, holds > 0 else { return false }

                holds -= 1
                held = { begin(synchronizer, byItself, rate, time) }
                return true
            }
            if !isHeld {
                begin(synchronizer, byItself, rate, time)
            }
        }
        method_setImplementation(byItselfMethod, imp_implementationWithBlock(beginBlock))
    }()

    /// The host time of the last one. A clock that starts by itself has one once it runs.
    static var last: Double? {
        lock.withLock { recorded } ?? begun
    }

    /// The host time at which a clock that wasn't given one gets to the time it starts from.
    static var begun: Double? {
        guard let begunClock = lock.withLock({ begunClock }) else { return nil }

        let timebase = begunClock.synchronizer.timebase
        guard timebase.rate > 0 else { return nil }

        return CMSyncConvertTime(begunClock.time, from: timebase, to: CMClockGetHostTimeClock()).seconds
    }

    /// Whether an output was told to start by itself and is held back from it.
    static var isHolding: Bool {
        lock.withLock { held != nil }
    }

    /// The next outputs that are to start by themselves don't, as if the system took forever.
    static func hold(_ count: Int = 1) {
        lock.withLock { holds = count }
    }

    /// The output that is held back starts.
    static func release() {
        lock.withLock {
            defer { held = nil }
            return held
        }?()
    }

    static func record(delayedBy seconds: Double = 0) {
        install
        lock.withLock {
            delay = seconds
            recorded = nil
            begunClock = nil
        }
    }

    static func end() {
        lock.withLock {
            delay = 0
            holds = 0
            held = nil
            begunClock = nil
        }
    }
}
#endif

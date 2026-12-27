#if os(macOS)
import AVFoundation
import Foundation
import ObjectiveC

/// Tells when the audio clock starts at a host time, and can make such a start take longer to ask for, as a slow output
/// would. From `record()` until `end()`.
enum AudioStarts {

    private typealias SetRate = @convention(c) (AVSampleBufferRenderSynchronizer, Selector, Float, CMTime, CMTime) -> Void

    private static let lock = NSLock()
    private nonisolated(unsafe) static var delay = 0.0
    private nonisolated(unsafe) static var recorded: Double?

    /// Replaces the method once for the process.
    private static let install: Void = {
        let selector = NSSelectorFromString("setRate:time:atHostTime:")
        let method = class_getInstanceMethod(AVSampleBufferRenderSynchronizer.self, selector)!
        let setRate = unsafeBitCast(method_getImplementation(method), to: SetRate.self)
        let block: @convention(block) (AVSampleBufferRenderSynchronizer, Float, CMTime, CMTime) -> Void = {
            Thread.sleep(forTimeInterval: lock.withLock { delay })
            setRate($0, selector, $1, $2, $3)
            let start = $3.seconds
            lock.withLock { recorded = start }
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }()

    /// The host time of the last one.
    static var last: Double? {
        lock.withLock { recorded }
    }

    static func record(delayedBy seconds: Double = 0) {
        install
        lock.withLock {
            delay = seconds
            recorded = nil
        }
    }

    static func end() {
        lock.withLock { delay = 0 }
    }
}
#endif

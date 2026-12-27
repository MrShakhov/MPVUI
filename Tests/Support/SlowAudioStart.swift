#if os(macOS)
import AVFoundation
import Foundation
import ObjectiveC

/// Makes a start of the audio clock at a host time take longer to ask for, as a slow output would, until `end()`.
enum SlowAudioStart {

    private typealias SetRate = @convention(c) (AVSampleBufferRenderSynchronizer, Selector, Float, CMTime, CMTime) -> Void

    private static let lock = NSLock()
    private nonisolated(unsafe) static var seconds = 0.0

    /// Replaces the method once for the process.
    private static let install: Void = {
        let selector = NSSelectorFromString("setRate:time:atHostTime:")
        let method = class_getInstanceMethod(AVSampleBufferRenderSynchronizer.self, selector)!
        let setRate = unsafeBitCast(method_getImplementation(method), to: SetRate.self)
        let block: @convention(block) (AVSampleBufferRenderSynchronizer, Float, CMTime, CMTime) -> Void = {
            Thread.sleep(forTimeInterval: lock.withLock { seconds })
            setRate($0, selector, $1, $2, $3)
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }()

    static func begin(seconds: Double) {
        install
        lock.withLock { self.seconds = seconds }
    }

    static func end() {
        lock.withLock { seconds = 0 }
    }
}
#endif

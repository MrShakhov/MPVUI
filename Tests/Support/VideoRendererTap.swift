#if os(macOS)
import AVFoundation
import Foundation
import ObjectiveC

/// Records when a layer's `AVSampleBufferVideoRenderer` gets each frame and when it is due, until `remove()`.
final class VideoRendererTap: @unchecked Sendable {

    struct Frame {

        /// The time on the renderer's clock at which the frame shows.
        let time: Double
        /// When the renderer got it, on the host clock.
        let enqueued: Double
        /// How long before it is due that was. `nil` while the clock stands.
        let notice: Double?

        /// When it is due on the host clock, which goes on while a start still waits.
        var due: Double? {
            notice.map { enqueued + $0 }
        }
    }

    private typealias Enqueue = @convention(c) (AVSampleBufferVideoRenderer, Selector, CMSampleBuffer) -> Void

    private typealias Flush = @convention(c) (AVSampleBufferVideoRenderer, Selector) -> Void

    private static let lock = NSLock()
    private nonisolated(unsafe) static var taps: [VideoRendererTap] = []

    /// Replaces the methods once for the process, since tests with a tap can overlap.
    private static let install: Void = {
        let selector = NSSelectorFromString("enqueueSampleBuffer:")
        let method = class_getInstanceMethod(AVSampleBufferVideoRenderer.self, selector)!
        let enqueue = unsafeBitCast(method_getImplementation(method), to: Enqueue.self)
        let block: @convention(block) (AVSampleBufferVideoRenderer, CMSampleBuffer) -> Void = { renderer, frame in
            lock.withLock { taps.first { $0.renderer === renderer }?.record(frame) }
            enqueue(renderer, selector, frame)
        }
        method_setImplementation(method, imp_implementationWithBlock(block))

        let isLost = NSSelectorFromString("requiresFlushToResumeDecoding")
        let isLostMethod = class_getInstanceMethod(AVSampleBufferVideoRenderer.self, isLost)!
        let isLostBlock: @convention(block) (AVSampleBufferVideoRenderer) -> Bool = { renderer in
            lock.withLock { taps.first { $0.renderer === renderer }?.hasLostFrames ?? false }
        }
        method_setImplementation(isLostMethod, imp_implementationWithBlock(isLostBlock))

        let flush = NSSelectorFromString("flush")
        let flushMethod = class_getInstanceMethod(AVSampleBufferVideoRenderer.self, flush)!
        let flushRenderer = unsafeBitCast(method_getImplementation(flushMethod), to: Flush.self)
        let flushBlock: @convention(block) (AVSampleBufferVideoRenderer) -> Void = { renderer in
            lock.withLock { taps.first { $0.renderer === renderer }?.hasLostFrames = false }
            flushRenderer(renderer, flush)
        }
        method_setImplementation(flushMethod, imp_implementationWithBlock(flushBlock))
    }()

    /// The host clock, in seconds.
    static var now: Double {
        CMClockGetTime(CMClockGetHostTimeClock()).seconds
    }

    private let renderer: AVSampleBufferVideoRenderer
    private var recorded: [Frame] = []
    private var hasLostFrames = false

    /// In the order they came.
    var frames: [Frame] {
        Self.lock.withLock { recorded }
    }

    /// The renderer's clock. A start that is set but still ahead already runs it, from an earlier time.
    var clock: Double {
        renderer.timebase.time.seconds
    }

    init(_ layer: AVSampleBufferDisplayLayer) {
        renderer = layer.sampleBufferRenderer
        Self.install
        Self.lock.withLock { Self.taps.append(self) }
    }

    /// Makes the renderer say that it needs a flush, as after the app was in the background.
    func loseFrames() {
        Self.lock.withLock { hasLostFrames = true }
    }

    func remove() {
        Self.lock.withLock { Self.taps.removeAll { $0 === self } }
    }

    private func record(_ frame: CMSampleBuffer) {
        let time = frame.presentationTimeStamp.seconds
        let notice = renderer.timebase.rate > 0 ? time - renderer.timebase.time.seconds : nil
        recorded.append(Frame(time: time, enqueued: Self.now, notice: notice))
    }
}
#endif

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
        /// The renderer's clock then.
        let clock: Double
        /// How long before it is due that was. `nil` while the clock stands.
        let notice: Double?
        /// Whether a subtitle frame has anything in it. `nil` for a picture.
        let isDrawn: Bool?

        /// When it is due on the host clock, which goes on while a start still waits.
        var due: Double? {
            notice.map { enqueued + $0 }
        }
    }

    private typealias Enqueue = @convention(c) (AVSampleBufferVideoRenderer, Selector, CMSampleBuffer) -> Void

    private typealias Flush = @convention(c) (AVSampleBufferVideoRenderer, Selector) -> Void

    private typealias Status = @convention(c) (AVSampleBufferVideoRenderer, Selector)
        -> AVQueuedSampleBufferRenderingStatus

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

        let status = NSSelectorFromString("status")
        let statusMethod = class_getInstanceMethod(AVSampleBufferVideoRenderer.self, status)!
        let rendererStatus = unsafeBitCast(method_getImplementation(statusMethod), to: Status.self)
        let statusBlock: @convention(block) (AVSampleBufferVideoRenderer) -> AVQueuedSampleBufferRenderingStatus = { renderer in
            let hasFailed = lock.withLock { taps.first { $0.renderer === renderer }?.hasFailed ?? false }
            return hasFailed ? .failed : rendererStatus(renderer, status)
        }
        method_setImplementation(statusMethod, imp_implementationWithBlock(statusBlock))

        let flush = NSSelectorFromString("flush")
        let flushMethod = class_getInstanceMethod(AVSampleBufferVideoRenderer.self, flush)!
        let flushRenderer = unsafeBitCast(method_getImplementation(flushMethod), to: Flush.self)
        let flushBlock: @convention(block) (AVSampleBufferVideoRenderer) -> Void = { renderer in
            lock.withLock { taps.first { $0.renderer === renderer }?.recordFlush() }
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
    private var recordedFlushes: [Int] = []
    private var hasLostFrames = false
    private var hasFailed = false

    /// In the order they came.
    var frames: [Frame] {
        Self.lock.withLock { recorded }
    }

    /// How many frames had come before each flush, which takes those that haven't shown yet.
    var flushes: [Int] {
        Self.lock.withLock { recordedFlushes }
    }

    /// The renderer's clock. A start that is set but still ahead already runs it, from an earlier time.
    var clock: Double {
        renderer.timebase.time.seconds
    }

    /// Whether the renderer has been told to run, which can be before the start.
    var isRunning: Bool {
        renderer.timebase.rate > 0
    }

    init(_ layer: AVSampleBufferDisplayLayer) {
        renderer = layer.sampleBufferRenderer
        Self.install
        Self.lock.withLock { Self.taps.append(self) }
    }

    /// Makes the renderer say that it needs a flush, as after the app was in the background. Apple's header says that
    /// it fails then too.
    func loseFrames(failing: Bool) {
        Self.lock.withLock {
            hasLostFrames = true
            hasFailed = failing
        }
    }

    func remove() {
        Self.lock.withLock { Self.taps.removeAll { $0 === self } }
    }

    private func recordFlush() {
        recordedFlushes.append(recorded.count)
        hasLostFrames = false
        hasFailed = false
    }

    private func record(_ frame: CMSampleBuffer) {
        let time = frame.presentationTimeStamp.seconds
        let clock = clock
        let notice = renderer.timebase.rate > 0 ? time - clock : nil
        let image = CMSampleBufferGetImageBuffer(frame)
        let isDrawn = image.flatMap {
            CVPixelBufferGetPixelFormatType($0) == kCVPixelFormatType_32BGRA ? $0.visiblePixels > 0 : nil
        }
        recorded.append(Frame(time: time, enqueued: Self.now, clock: clock, notice: notice, isDrawn: isDrawn))
    }
}
#endif

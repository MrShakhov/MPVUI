#if os(macOS)
import AVFoundation
import Foundation
import ObjectiveC

/// Records when a layer's `AVSampleBufferVideoRenderer` gets each frame and when it is due. Affects the whole process
/// until `remove()`.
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

    /// The host clock, in seconds.
    static var now: Double {
        CMClockGetTime(CMClockGetHostTimeClock()).seconds
    }

    private let lock = NSLock()
    private let renderer: AVSampleBufferVideoRenderer
    private let method: Method
    private let original: IMP
    private var recorded: [Frame] = []

    /// In the order they came.
    var frames: [Frame] {
        lock.withLock { recorded }
    }

    /// The renderer's clock. A start that is set but still ahead already runs it, from an earlier time.
    var clock: Double {
        renderer.timebase.time.seconds
    }

    init(_ layer: AVSampleBufferDisplayLayer) {
        renderer = layer.sampleBufferRenderer
        let selector = NSSelectorFromString("enqueueSampleBuffer:")
        method = class_getInstanceMethod(type(of: renderer), selector)!
        original = method_getImplementation(method)
        let enqueue = unsafeBitCast(original, to: Enqueue.self)
        let block: @convention(block) (AVSampleBufferVideoRenderer, CMSampleBuffer) -> Void = { [self] target, frame in
            if target === renderer {
                let time = frame.presentationTimeStamp.seconds
                let notice = target.timebase.rate > 0 ? time - target.timebase.time.seconds : nil
                lock.withLock { recorded.append(Frame(time: time, enqueued: Self.now, notice: notice)) }
            }
            enqueue(target, selector, frame)
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }

    func remove() {
        method_setImplementation(method, original)
    }
}
#endif

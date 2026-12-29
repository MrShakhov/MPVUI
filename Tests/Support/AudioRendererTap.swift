import AVFoundation
import Foundation
import ObjectiveC

/// Records what `AVSampleBufferAudioRenderer`s get and when it is dropped, and can make one stop asking for more.
/// Affects the whole process until `remove()`.
final class AudioRendererTap: @unchecked Sendable {

    private typealias Enqueue = @convention(c) (AVSampleBufferAudioRenderer, Selector, CMSampleBuffer) -> Void
    private typealias Flush = @convention(c) (AVSampleBufferAudioRenderer, Selector) -> Void
    private typealias AddRenderer = @convention(c) (AVSampleBufferRenderSynchronizer, Selector, AnyObject) -> Void
    private typealias SetRate = @convention(c) (AVSampleBufferRenderSynchronizer, Selector, Float) -> Void
    private typealias Request = @convention(c) (
        AVSampleBufferAudioRenderer,
        Selector,
        DispatchQueue,
        @escaping @convention(block) () -> Void
    )
        -> Void

    private let lock = NSLock()
    private var audible = 0.0
    private var silent = 0.0
    private var short = 0
    private var dropped: [(time: ContinuousClock.Instant, seconds: Double)] = []
    private var restore: [() -> Void] = []
    private var latest: AVSampleBufferAudioRenderer?
    private var latestEnd = CMTime.invalid
    private var synchronizer: AVSampleBufferRenderSynchronizer?
    // Kept alive, so that no new renderer gets its address.
    private var stalled: AVSampleBufferAudioRenderer?

    /// Seconds of audio with sound and without any, queued since the last flush.
    var queued: (audible: Double, silent: Double) {
        lock.withLock { (audible, silent) }
    }

    /// Buffers of less than 0.1 s, since the start.
    var shortBuffers: Int {
        lock.withLock { short }
    }

    /// When queued audio was dropped, played or not, and how much of it there was. An output that has played all it got
    /// stops without a flush.
    var flushes: [(time: ContinuousClock.Instant, seconds: Double)] {
        lock.withLock { dropped }
    }

    /// Seconds of audio that the renderer that got samples last still has to play.
    var reserve: Double? {
        lock.withLock {
            guard let latest, latestEnd.isNumeric else { return nil }

            return (latestEnd - latest.timebase.time).seconds
        }
    }

    /// Whether the clock of the newest output stands and isn't told to run.
    var isStopped: Bool {
        lock.withLock { synchronizer }.map { $0.rate == 0 && $0.timebase.rate == 0 } ?? true
    }

    init() {
        replace("enqueueSampleBuffer:") { original in
            let enqueue = unsafeBitCast(original, to: Enqueue.self)
            let block: @convention(block) (AVSampleBufferAudioRenderer, CMSampleBuffer) -> Void = { [self] renderer, samples in
                add(samples, to: renderer)
                enqueue(renderer, Selector(("enqueueSampleBuffer:")), samples)
            }
            return block
        }
        replace("flush") { original in
            let flush = unsafeBitCast(original, to: Flush.self)
            let block: @convention(block) (AVSampleBufferAudioRenderer) -> Void = { [self] renderer in
                lock.withLock { drop() }
                flush(renderer, Selector(("flush")))
            }
            return block
        }
        replace("addRenderer:", of: AVSampleBufferRenderSynchronizer.self) { original in
            let addRenderer = unsafeBitCast(original, to: AddRenderer.self)
            let block: @convention(block) (AVSampleBufferRenderSynchronizer, AnyObject) -> Void = { [self] synchronizer, renderer in
                lock.withLock { self.synchronizer = synchronizer }
                addRenderer(synchronizer, Selector(("addRenderer:")), renderer)
            }
            return block
        }
        replace("setRate:", of: AVSampleBufferRenderSynchronizer.self) { original in
            let setRate = unsafeBitCast(original, to: SetRate.self)
            let block: @convention(block) (AVSampleBufferRenderSynchronizer, Float) -> Void = { [self] synchronizer, rate in
                lock.withLock {
                    if rate == 0,
                       latestEnd.isNumeric,
                       synchronizer.currentTime() >= latestEnd,
                       synchronizer.renderers.contains(where: { $0 === latest })
                    {
                        drop()
                    }
                }
                setRate(synchronizer, Selector(("setRate:")), rate)
            }
            return block
        }
        replace("requestMediaDataWhenReadyOnQueue:usingBlock:") { original in
            let request = unsafeBitCast(original, to: Request.self)
            let block: @convention(block) (AVSampleBufferAudioRenderer, DispatchQueue, @escaping @convention(block) () -> Void)
                -> Void = { [self] renderer, queue, feed in
                    request(renderer, Selector(("requestMediaDataWhenReadyOnQueue:usingBlock:")), queue) { [self, weak renderer] in
                        if let renderer, lock.withLock({ stalled === renderer }) {
                            renderer.stopRequestingMediaData()
                        } else {
                            feed()
                        }
                    }
                }
            return block
        }
    }

    /// The renderer that got samples last asks for no more, as one that has failed. Its clock runs on.
    func stall() {
        lock.withLock { stalled = latest }
    }

    /// It takes audio again, once it is asked to.
    func endStall() {
        lock.withLock { stalled = nil }
    }

    /// The clock of the newest output stands from now on, as when it has failed. The output isn't told.
    func stopClock() {
        lock.withLock { synchronizer }?.rate = 0
    }

    /// The system says that it has dropped what the output held, as after a change of the route.
    func reportFlush() {
        NotificationCenter.default.post(
            name: .AVSampleBufferAudioRendererWasFlushedAutomatically,
            object: lock.withLock { latest }
        )
    }

    func remove() {
        restore.forEach { $0() }
        restore = []
    }

    private func drop() {
        if audible + silent > 0 {
            dropped.append((.now, audible + silent))
        }
        (audible, silent) = (0, 0)
        latestEnd = .invalid
    }

    private func add(_ samples: CMSampleBuffer, to renderer: AVSampleBufferAudioRenderer) {
        guard let bytes = try? samples.dataBuffer?.dataBytes() else { return }

        lock.withLock {
            latest = renderer
            latestEnd = samples.presentationTimeStamp + samples.duration
            if samples.duration.seconds < 0.0999 {
                short += 1
            }
            if bytes.contains(where: { $0 != 0 }) {
                audible += samples.duration.seconds
            } else {
                silent += samples.duration.seconds
            }
        }
    }

    private func replace(
        _ name: String,
        of type: AnyClass = AVSampleBufferAudioRenderer.self,
        with makeBlock: (IMP) -> Any
    ) {
        let method = class_getInstanceMethod(type, Selector((name)))!
        let original = method_getImplementation(method)
        method_setImplementation(method, imp_implementationWithBlock(makeBlock(original)))
        restore.append { method_setImplementation(method, original) }
    }
}

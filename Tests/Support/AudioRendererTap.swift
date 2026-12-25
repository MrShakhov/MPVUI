import AVFoundation
import Foundation
import ObjectiveC

/// Records what `AVSampleBufferAudioRenderer`s get and when it is dropped, and can make one stop asking for more.
/// Affects the whole process until `remove()`.
final class AudioRendererTap: @unchecked Sendable {

    private typealias Enqueue = @convention(c) (AVSampleBufferAudioRenderer, Selector, CMSampleBuffer) -> Void
    private typealias Flush = @convention(c) (AVSampleBufferAudioRenderer, Selector) -> Void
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

    /// When queued audio was dropped, played or not, and how much of it there was.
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
                lock.withLock {
                    if audible + silent > 0 {
                        dropped.append((.now, audible + silent))
                    }
                    (audible, silent) = (0, 0)
                    latestEnd = .invalid
                }
                flush(renderer, Selector(("flush")))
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

    func remove() {
        restore.forEach { $0() }
        restore = []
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

    private func replace(_ name: String, with makeBlock: (IMP) -> Any) {
        let method = class_getInstanceMethod(AVSampleBufferAudioRenderer.self, Selector((name)))!
        let original = method_getImplementation(method)
        method_setImplementation(method, imp_implementationWithBlock(makeBlock(original)))
        restore.append { method_setImplementation(method, original) }
    }
}

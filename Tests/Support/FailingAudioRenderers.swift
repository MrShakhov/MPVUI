import AVFoundation
import Foundation
import ObjectiveC

/// Makes `AVSampleBufferAudioRenderer`s fail when they get samples, as the system reports it: a terminal
/// status that key-value observers see. Affects the whole process until `remove()`.
final class FailingAudioRenderers: @unchecked Sendable {

    private typealias Enqueue = @convention(c) (AVSampleBufferAudioRenderer, Selector, CMSampleBuffer) -> Void
    private typealias Status = @convention(c) (AVSampleBufferAudioRenderer, Selector) -> Int

    private let lock = NSLock()
    private var remaining = 0
    private var latest: AVSampleBufferAudioRenderer?
    // Kept alive, so that no new renderer gets a failed one's address.
    private var failed: [AVSampleBufferAudioRenderer] = []
    private var restore: [() -> Void] = []

    var count: Int {
        lock.withLock { failed.count }
    }

    init() {
        replace("enqueueSampleBuffer:") { original in
            let enqueue = unsafeBitCast(original, to: Enqueue.self)
            let block: @convention(block) (AVSampleBufferAudioRenderer, CMSampleBuffer) -> Void = { [self] renderer, samples in
                if fail(renderer) {
                    renderer.willChangeValue(forKey: "status")
                    renderer.didChangeValue(forKey: "status")
                } else if !hasFailed(renderer) {
                    lock.withLock { latest = renderer }
                    enqueue(renderer, Selector(("enqueueSampleBuffer:")), samples)
                }
            }
            return block
        }
        replace("status") { original in
            let status = unsafeBitCast(original, to: Status.self)
            let block: @convention(block) (AVSampleBufferAudioRenderer) -> Int = { [self] renderer in
                hasFailed(renderer) ? AVQueuedSampleBufferRenderingStatus.failed.rawValue : status(renderer, Selector(("status")))
            }
            return block
        }
    }

    func failNext(_ count: Int) {
        lock.withLock { remaining = count }
    }

    /// The one that got samples last fails now.
    func failLatest() {
        lock.withLock { latest.map { failed.append($0) } }
    }

    func remove() {
        restore.forEach { $0() }
        restore = []
    }

    private func hasFailed(_ renderer: AVSampleBufferAudioRenderer) -> Bool {
        lock.withLock { failed.contains { $0 === renderer } }
    }

    private func fail(_ renderer: AVSampleBufferAudioRenderer) -> Bool {
        lock.withLock {
            guard remaining > 0, !failed.contains(where: { $0 === renderer }) else { return false }

            remaining -= 1
            failed.append(renderer)
            return true
        }
    }

    private func replace(_ name: String, with makeBlock: (IMP) -> Any) {
        let method = class_getInstanceMethod(AVSampleBufferAudioRenderer.self, Selector((name)))!
        let original = method_getImplementation(method)
        method_setImplementation(method, imp_implementationWithBlock(makeBlock(original)))
        restore.append { method_setImplementation(method, original) }
    }
}

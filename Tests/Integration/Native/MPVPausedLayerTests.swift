import AVFoundation
import Foundation
import Libmpv
@testable import MPVCore
@testable import MPVUI
import ObjectiveC
import Testing

/// What the display layers hold around a pause: the picture, the subtitle layer, and their clock.
@Suite(.tags(.integration, .nativePatch), .serialized)
@MainActor
struct MPVPausedLayerTests {

    @Test
    func `a paused seek keeps the picture until the next one replaces it`() async throws {
        let stream = try SeekGatedMediaStream(TestPaths.multitrackMedia)
        let fixture = PlaybackFixture(configuration: .init(
            additionalOptions: ["ao": "null", "cache": "no", "demuxer-seekable-cache": "no", "osd-level": "0", "sid": "no"],
            automaticallyPlays: false,
            videoOutput: .sampleBuffer
        ))
        defer {
            stream.resume()
            withExtendedLifetime(stream) { fixture.close() }
        }
        let player = fixture.player
        let engine = try #require(player.engine)
        try engine.queue.sync {
            engine.createHandle()
            let context = Unmanaged.passUnretained(stream).toOpaque()
            try #require(mpv_stream_cb_add_ro(#require(engine.handle), "gated", context, SeekGatedMediaStream.open) >= 0)
        }
        try player.load(#require(URL(string: "gated://media")), playAutomatically: false)

        let picture = player.sampleBufferDisplayLayer
        let subtitleSamples = try EnqueuedSamples(player.sampleBufferOSDLayer.sampleBufferRenderer)
        defer { subtitleSamples.stop() }
        try await eventually("the first picture") { picture.isReadyForDisplay }

        let emptied = Counter()
        let observation = picture.observe(\.isReadyForDisplay) { layer, _ in
            if !layer.isReadyForDisplay {
                emptied.increment()
            }
        }
        defer { observation.invalidate() }

        stream.arm()
        player.seek(to: .seconds(8))
        try await eventually("the seek reaches the stream") { stream.isBlocked }
        // mpv has reset the output by now, and no new picture can arrive.
        try await Task.sleep(for: .milliseconds(100))
        #expect(picture.isReadyForDisplay)
        stream.resume()
        try await eventually("the first seek ends") { abs(player.position.seconds - 8) < 0.1 }
        try await Task.sleep(for: .milliseconds(50))
        // The first frame may clear what an earlier player left in the subtitle layer.
        let samples = subtitleSamples.count

        for target in [2.0, 7.0, 3.0] {
            player.seek(to: .seconds(target))
            try await eventually("the seek to \(target) ends") { abs(player.position.seconds - target) < 0.1 }
            try await Task.sleep(for: .milliseconds(50))
            #expect(picture.isReadyForDisplay)
        }

        #expect(emptied.value == 0)
        // An empty sample would be stretched over the picture.
        #expect(subtitleSamples.count == samples)
        #expect(player.lastError == nil)
    }

    /// The Apple TV shows a frame on time only if it was queued more than about
    /// 120 ms before. Less than that drops frames at some starts.
    @Test
    func `frames are queued 250 ms ahead by default`() throws {
        let session = try NativePlaybackSession()
        defer { session.close() }

        #expect(session.property("options/avfoundation-queue-lead-ms") == .integer(250))
    }

    @Test
    func `the layers' clock continues where a pause stopped it`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        let player = fixture.player
        try await fixture.loadForVideoReadback(TestPaths.multitrackMedia)
        let layer = player.sampleBufferDisplayLayer
        try await eventually("the first picture") { layer.isReadyForDisplay && layer.controlTimebase != nil }
        let clock = try #require(layer.controlTimebase)

        for _ in 0 ..< 3 {
            player.play()
            try await eventually("playback moves the clock") { CMTimebaseGetRate(clock) > 0 }
            try await Task.sleep(for: .milliseconds(300))
            _ = try #require(await player.pauseAndWait())
            try await eventually("the pause stops the clock") { CMTimebaseGetRate(clock) == 0 }

            let stopped = CMTimebaseGetTime(clock).seconds
            let resumed = ClockRecorder(clock)
            player.play()
            try await Task.sleep(for: .milliseconds(400))
            let times = resumed.stop()

            #expect(try #require(times.last) > stopped + 0.1, "The clock didn't start again")
            // Time that passes between two readings isn't a jump.
            #expect(resumed.largestStepBack < 0.001)
            #expect(resumed.largestStepAhead < 0.04)
            #expect(try abs(#require(times.first) - stopped) < 0.001)
        }
    }
}

/// Counts the samples handed to one renderer.
private final class EnqueuedSamples {

    private typealias Enqueue = @convention(c) (AnyObject, Selector, CMSampleBuffer) -> Void

    private let counter = Counter()
    private let method: Method
    private let original: IMP

    var count: Int { counter.value }

    init(_ renderer: AVSampleBufferVideoRenderer) throws {
        let selector = #selector(AVSampleBufferVideoRenderer.enqueue(_:))
        method = try #require(class_getInstanceMethod(type(of: renderer), selector))
        original = method_getImplementation(method)

        let enqueue = unsafeBitCast(original, to: Enqueue.self)
        let identifier = ObjectIdentifier(renderer)
        let counter = counter
        let block: @convention(block) (AnyObject, CMSampleBuffer) -> Void = { target, sample in
            if ObjectIdentifier(target) == identifier {
                counter.increment()
            }
            enqueue(target, selector, sample)
        }
        method_setImplementation(method, imp_implementationWithBlock(block))
    }

    func stop() {
        method_setImplementation(method, original)
    }
}

/// Reads a timebase every two milliseconds and compares its steps with the host clock's.
private final class ClockRecorder: @unchecked Sendable {

    private(set) var largestStepBack = 0.0
    private(set) var largestStepAhead = 0.0

    private let lock = NSLock()
    private let finished = DispatchSemaphore(value: 0)
    private var isRunning = true
    private var times: [Double] = []

    init(_ clock: CMTimebase) {
        times = [CMTimebaseGetTime(clock).seconds]
        Thread.detachNewThread { [self] in
            var host = CMClockGetTime(CMClockGetHostTimeClock()).seconds
            while lock.withLock({ isRunning }) {
                usleep(2000)
                let time = CMTimebaseGetTime(clock).seconds
                let now = CMClockGetTime(CMClockGetHostTimeClock()).seconds
                let step = time - times.last!
                largestStepBack = max(largestStepBack, -step)
                largestStepAhead = max(largestStepAhead, step - (now - host))
                times.append(time)
                host = now
            }
            finished.signal()
        }
    }

    func stop() -> [Double] {
        lock.withLock { isRunning = false }
        finished.wait()
        return times
    }
}

private final class Counter: @unchecked Sendable {

    private let lock = NSLock()
    private var count = 0

    var value: Int { lock.withLock { count } }

    func increment() { lock.withLock { count += 1 } }
}

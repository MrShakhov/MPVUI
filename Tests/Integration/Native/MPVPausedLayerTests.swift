import AVFoundation
import Foundation
@testable import MPVCore
@testable import MPVUI
import ObjectiveC
import Testing

/// What the display layers hold around a pause: the picture, the subtitle layer, and their clock.
@Suite(.tags(.integration, .nativePatch), .serialized)
@MainActor
struct MPVPausedLayerTests {

    #if os(macOS)
    @Test
    func `a paused seek keeps the picture until the next one replaces it`() async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let stream = try GatedMediaStream(TestPaths.multitrackMedia)
        let session = try screen.session(options: [
            "cache": "no",
            "demuxer-seekable-cache": "no",
            "osd-level": "0",
            "sid": "no",
        ])
        defer {
            stream.resume()
            withExtendedLifetime(stream) { session.close() }
        }
        try session.registerStream(
            protocol: "gated",
            userData: Unmanaged.passUnretained(stream).toOpaque(),
            open: GatedMediaStream.open
        )
        let picture = screen.video
        let subtitleSamples = try EnqueuedSamples(screen.subtitles.sampleBufferRenderer)
        defer { subtitleSamples.stop() }
        try await session.load(argument: "gated://media", named: "the gated film")
        try await eventually("the first picture") { picture.isReadyForDisplay }

        func seek(to target: Double) throws {
            try session.command(["seek", String(target), "absolute+exact"])
        }
        func isAt(_ target: Double) -> Bool {
            session.property("seeking")?.boolValue == false
                && abs((session.property("time-pos")?.doubleValue ?? -1) - target) < 0.1
        }

        let emptied = Counter()
        let observation = picture.observe(\.isReadyForDisplay, options: .new) { _, change in
            if change.newValue == false {
                emptied.increment()
            }
        }
        defer { observation.invalidate() }

        stream.hold(.seek)
        try seek(to: 8)
        try await eventually("the seek reaches the stream") { stream.isBlocked }
        // mpv has reset the output by now, and no new picture can arrive.
        try await Task.sleep(for: .milliseconds(100))
        #expect(picture.isReadyForDisplay)
        stream.resume()
        try await eventually("the first seek ends") { isAt(8) }
        try await Task.sleep(for: .milliseconds(50))
        // The first frame may clear what an earlier player left in the subtitle layer.
        let samples = subtitleSamples.count

        for target in [2.0, 7.0, 3.0] {
            try seek(to: target)
            try await eventually("the seek to \(target) ends") { isAt(target) }
            try await Task.sleep(for: .milliseconds(50))
            #expect(picture.isReadyForDisplay)
        }

        #expect(emptied.value == 0)
        // An empty sample would be stretched over the picture.
        #expect(subtitleSamples.count == samples)
    }
    #endif

    /// The layer says when it has room. The queue lead is there to compare with that: the Apple TV shows a frame on time
    /// only if it was queued more than about 120 ms before, so a smaller one drops frames at some starts.
    @Test
    func `the layer's own queue is kept full by default`() throws {
        let session = try NativePlaybackSession()
        defer { session.close() }

        #expect(session.property("options/avfoundation-frame-queue")?.stringValue == "layer")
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
            player.pause()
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

    #if os(macOS)
    /// The layer takes no frame while it is full, and it makes no room while its clock stands still.
    @Test
    func `a short pause with a full layer drops no frames`() async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let session = try screen.session(options: [:])
        defer { session.close() }
        func position() -> Double {
            session.property("time-pos")?.doubleValue ?? 0
        }
        try await session.load(TestPaths.multitrackMedia)
        try session.command(["set", "pause", "no"])
        try await eventually("the layer is full") { position() > 1 }

        let dropped = try #require(session.property("frame-drop-count")?.integerValue)
        for _ in 0 ..< 4 {
            try session.command(["set", "pause", "yes"])
            try await eventually("the pause") { session.property("core-idle")?.boolValue == true }
            let stopped = position()
            try session.command(["set", "pause", "no"])
            // Longer than the queue lead: a frame the layer doesn't take is dropped at its deadline.
            try await eventually("playback goes on") { position() > stopped + 0.6 }
            #expect(session.property("frame-drop-count")?.integerValue == dropped)
        }
    }
    #endif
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

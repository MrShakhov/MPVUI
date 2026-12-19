import AVFoundation
import Foundation
import Libmpv
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.integration), .serialized, .timeLimit(.minutes(1)))
@MainActor
struct MPVPauseCompletionTests {

    @Test
    func `an awaited pause returns the announced frame once its queued frames have played`() async throws {
        let session = PausableSession()
        defer { session.close() }
        let engine = session.engine
        try await session.load(TestPaths.baselineMedia)

        for _ in 0 ..< 3 {
            try await session.play()

            let announced = try #require(await engine.pauseReadingPosition())
            try #require(session.isPlayingQueuedFrames, "The pause took effect before the wait began")

            async let first = engine.pauseAndWait()
            async let second = engine.pauseAndWait()
            let positions = await [first, second]

            #expect(session.flag("core-idle") == true)
            #expect(positions == [announced, announced])
        }
    }

    @Test
    func `a start at a host time right after an awaited pause keeps that time`() async throws {
        let session = PausableSession()
        defer { session.close() }
        try await session.load(TestPaths.baselineMedia)
        try await session.play()

        _ = try #require(await session.engine.pauseAndWait())

        try await session.expectStartKeepsHostTime()
    }

    @Test
    func `a core idled by buffering applies the pause that still waits for its frames`() async throws {
        let session = PausableSession()
        defer { session.close() }
        let engine = session.engine
        try await session.load(TestPaths.baselineMedia)
        try await session.play()

        let position = await withCheckedContinuation { continuation in
            engine.queue.async {
                engine.setPlayingImmediately(false)
                #expect(engine.getFlag("core-idle") == false, "The pause took effect before the core idled")
                engine.pauseRequests.append(.init(cancellation: .init(), continuation: continuation))
                engine.completePauses()
            }
        }

        #expect(position != nil)
        #expect(session.flag("core-idle") == true)
        try await session.expectStartKeepsHostTime()
    }

    @Test(arguments: ["play", "raw unpause", "load", "stop", "raw stop", "shutdown", "cancel"])
    func `whatever ends the pause first ends the wait without a position`(action: String) async throws {
        let session = PausableSession()
        defer { session.close() }
        let engine = session.engine
        try await session.load(TestPaths.multitrackMedia)
        try await session.play()

        let wait = Task { await engine.pauseAndWait() }
        try await eventually("the wait begins", pollInterval: .milliseconds(5)) { session.isWaiting }

        switch action {
        case "play": engine.play()
        case "raw unpause": engine.command(["set", "pause", "no"])
        case "load": engine.load(TestPaths.baselineMedia, playAutomatically: false, startTime: nil, generation: 2)
        case "stop": engine.stop()
        case "raw stop": engine.command(["stop"])
        case "shutdown": engine.shutdownSynchronously()
        default: wait.cancel()
        }

        // Long before the end of the file, which would end the wait too.
        try await eventually("the wait ends", timeout: .seconds(3)) { !session.isWaiting }
        #expect(await wait.value == nil)
    }

    @Test(arguments: ["seek", "raw seek", "position", "position alias"])
    func `a seek ends the wait`(action: String) async throws {
        let session = PausableSession()
        defer { session.close() }
        let engine = session.engine
        try await session.load(TestPaths.multitrackMedia)
        try await session.play()

        let wait = Task { await engine.pauseAndWait() }
        try await eventually("the wait begins", pollInterval: .milliseconds(5)) { session.isWaiting }

        switch action {
        case "seek": engine.seek(to: .seconds(5))
        case "raw seek": engine.command(["set", "time-pos", "5"])
        case "position": engine.setProperty("time-pos", to: "5")
        default: engine.setProperty("playback-time", to: "5")
        }

        #expect(await wait.value == nil)
    }

    @Test(arguments: ["seek", "raw seek", "position", "position alias"])
    func `a pause right after a seek never returns the position before it`(action: String) async throws {
        let session = PausableSession()
        defer { session.close() }
        let engine = session.engine
        try await session.load(TestPaths.multitrackMedia)

        // mpv may start each seek before or after the pause idles it. The repeats meet both orders.
        for attempt in 0 ..< 60 {
            let target = attempt.isMultiple(of: 2) ? 5 : 2

            // Holding the queue makes mpv get the pause right after the seek.
            engine.queue.async { usleep(5000) }
            switch action {
            case "seek": engine.seek(to: .seconds(target))
            case "raw seek": engine.command(["seek", "\(target)", "absolute+exact"])
            case "position": engine.setProperty("time-pos", to: "\(target)")
            default: engine.setProperty("playback-time", to: "\(target)")
            }

            if let position = await engine.pauseAndWait() {
                try #require(abs(position.seconds - Double(target)) < 0.1, "Attempt \(attempt)")
            }
            try await eventually("the seek ends", pollInterval: .milliseconds(2)) {
                engine.queue.sync {
                    engine.getFlag("seeking") == false && abs((engine.getDouble("time-pos") ?? 0) - Double(target)) < 0.1
                }
            }
        }
    }

    @Test(arguments: ["command", "property"])
    func `a seek sent after mpv confirmed the pause still ends the wait`(action: String) async throws {
        let session = PausableSession()
        defer { session.close() }
        let engine = session.engine
        try await session.load(TestPaths.multitrackMedia)

        // mpv may start each seek before or after the events are read. The repeats meet both orders.
        for attempt in 0 ..< 30 {
            let target = attempt.isMultiple(of: 2) ? 5 : 2

            let position = await withCheckedContinuation { continuation in
                engine.queue.async {
                    engine.drainEvents()
                    engine.pauseRequests.append(.init(cancellation: .init(), continuation: continuation))
                    engine.confirmPauses()
                    // Time for mpv to answer. The queue reads the answer after the seek.
                    usleep(2000)

                    if action == "command" {
                        #expect(engine.runCommand(["seek", "\(target)", "absolute+exact"]) >= 0)
                    } else {
                        engine.setPropertyImmediatelyOrDefer("time-pos", to: "\(target)")
                    }
                    engine.drainEvents()
                }
            }

            try #require(position == nil, "Attempt \(attempt)")
            try await eventually("the seek ends", pollInterval: .milliseconds(2)) {
                engine.queue.sync {
                    engine.getFlag("seeking") == false && abs((engine.getDouble("time-pos") ?? 0) - Double(target)) < 0.1
                }
            }
        }
    }

    @Test(arguments: ["play", "raw unpause"])
    func `playing while the core idles for buffering ends the wait without a position`(action: String) async throws {
        let session = PausableSession()
        defer { session.close() }
        let engine = session.engine
        try await session.load(TestPaths.baselineMedia)
        try await session.play()

        let position = await withCheckedContinuation { continuation in
            engine.queue.async {
                // The hold idles the core as buffering does.
                #expect(engine.setPropertyImmediately("playback-hold", to: "yes") >= 0)
                engine.setPlayingImmediately(false)
                engine.pauseRequests.append(.init(cancellation: .init(), continuation: continuation))

                if action == "play" {
                    engine.setPlayingImmediately(true)
                    #expect(engine.pauseRequests.isEmpty)
                } else {
                    #expect(engine.runCommand(["set", "pause", "no"]) >= 0)
                }
                // mpv's answer can arrive before the unpause is reported.
                engine.completePauses()
            }
        }

        #expect(position == nil)
    }

    @Test
    func `a pause during a seek has no position to report`() async throws {
        let stream = try SeekGatedMediaStream(TestPaths.multitrackMedia)
        let session = PausableSession(options: ["cache": "no"])
        defer {
            stream.resume()
            withExtendedLifetime(stream) { session.close() }
        }
        let engine = session.engine
        try engine.queue.sync {
            engine.createHandle()
            let context = Unmanaged.passUnretained(stream).toOpaque()
            try #require(mpv_stream_cb_add_ro(#require(engine.handle), "gated", context, SeekGatedMediaStream.open) >= 0)
        }
        try await session.load(#require(URL(string: "gated://media")))
        try await session.play()

        stream.arm()
        engine.seek(to: .seconds(8))
        try await eventually("the seek reaches the stream") { stream.isBlocked }

        #expect(await engine.pauseAndWait() == nil)
    }

    @Test
    func `a core idled by the end of the file reports no position`() async throws {
        let session = PausableSession()
        defer { session.close() }
        let engine = session.engine
        try await session.load(TestPaths.multitrackMedia)
        try await session.play()

        let position = await withCheckedContinuation { continuation in
            engine.queue.async {
                engine.setPlayingImmediately(false)
                engine.pauseRequests.append(.init(cancellation: .init(), continuation: continuation))
                #expect(engine.runCommand(["stop"]) >= 0)

                // The core can idle before the end's event is handled, so this queue handles none.
                for _ in 0 ..< 1000 where engine.getFlag("core-idle") == false {
                    usleep(1000)
                }
                engine.completePauses()
            }
        }

        #expect(position == nil)
    }

    @Test
    func `a player that has stopped returns at once and one without a file returns nil`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        try await fixture.loadPaused()

        let position = try #require(await fixture.player.pauseAndWait())
        #expect(abs(position.seconds - 1) < 0.1)

        fixture.player.stop()
        #expect(await fixture.player.pauseAndWait() == nil)
    }

    @Test
    func `a position isn't returned for media loaded meanwhile`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        try await fixture.loadPaused()
        let player = fixture.player

        let engine = try #require(player.engine)

        // The wait can't end until its events are handled here.
        engine.eventDrainSource.suspend()
        defer { engine.eventDrainSource.resume() }
        let wait = Task { await player.pauseAndWait() }
        try await eventually("the wait begins") { engine.queue.sync { !engine.pauseRequests.isEmpty } }

        // The main actor stays busy until after the load, so the answer reaches the player last.
        let deadline = Date(timeIntervalSinceNow: 5)
        while engine.queue.sync(execute: { engine.drainEvents()
            return !engine.pauseRequests.isEmpty
        }), Date() < deadline {
            usleep(1000)
        }
        #expect(engine.queue.sync { engine.pauseRequests.isEmpty })
        player.load(TestPaths.multitrackMedia, playAutomatically: false)

        #expect(await wait.value == nil)
    }
}

/// A session with sample-buffer video, whose pauses first play the frames already queued.
@MainActor
private final class PausableSession {

    private final class Log: @unchecked Sendable {

        private let lock = NSLock()
        private var messages: [String] = []

        func append(_ message: String) {
            lock.withLock { messages.append(message) }
        }

        func contains(_ text: String) -> Bool {
            lock.withLock { messages.contains { $0.contains(text) } }
        }
    }

    let engine: MPVSession
    private let log = Log()
    private let layer = AVSampleBufferDisplayLayer()

    var isPlayingQueuedFrames: Bool {
        engine.queue.sync { engine.getFlag("pause") == true && engine.getFlag("core-idle") == false }
    }

    var isWaiting: Bool {
        engine.queue.sync { !engine.pauseRequests.isEmpty }
    }

    init(options: [String: String] = [:]) {
        let log = log
        engine = MPVSession(configuration: .init(
            additionalOptions: ["ao": "null", "avfoundation-queue-lead-ms": "1000"].merging(options) { _, new in new },
            automaticallyPlays: false,
            videoOutput: .sampleBuffer
        )) { emission in
            if case let .log(message) = emission.update {
                log.append(message.message)
            }
        }
        engine.attach(to: MPVRenderTarget(
            layerAddress: Int64(Int(bitPattern: Unmanaged.passUnretained(layer).toOpaque())),
            layerOwner: layer,
            drawableWidth: 320,
            drawableHeight: 180,
            usesExtendedDynamicRange: false,
            displaySupportsExtendedDynamicRange: false,
            outputHeadroom: 1
        ))
    }

    func close() {
        engine.shutdownSynchronously()
    }

    func flag(_ name: String) -> Bool? {
        engine.queue.sync { engine.getFlag(name) }
    }

    func load(_ url: URL) async throws {
        engine.load(url, playAutomatically: false, startTime: nil, generation: 1)
        try await eventually("the first frame") {
            engine.queue.sync { engine.isFileLoaded && engine.hasPlaybackStarted && engine.fatalPlaybackError == nil }
        }
    }

    /// Plays from the current position for long enough to queue the frames a pause plays first.
    func play() async throws {
        let target = engine.queue.sync { (engine.getDouble("time-pos") ?? 0) + 0.3 }
        engine.play()
        try await eventually("playback reaches \(target) s", pollInterval: .milliseconds(5)) {
            engine.queue.sync { (engine.getDouble("time-pos") ?? 0) >= target }
        }
    }

    /// mpv ignores the time of a start before a pause has taken effect, and logs it.
    func expectStartKeepsHostTime() async throws {
        engine.play(atHostTime: DispatchTime.now().uptimeNanoseconds + 200_000_000)
        try await eventually("the start reaches mpv") { flag("pause") == false }
        engine.queue.sync { engine.drainEvents() }
        await engine.synchronizeUpdates()

        #expect(!log.contains("the scheduled pause hadn't stopped yet"))
    }
}

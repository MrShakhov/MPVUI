import Foundation
import Libmpv
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.integration), .serialized)
@MainActor
struct MPVBufferingPolicyTests {

    @Test
    func `global read ahead and bitrate survive local changes`() async throws {
        let engine = MPVSession(configuration: .init(additionalOptions: ["ao": "null", "vid": "no"])) { _ in }
        defer { engine.shutdownSynchronously() }
        for generation in UInt64(1) ... 2 {
            engine.load(TestPaths.baselineMedia, playAutomatically: false, startTime: nil, generation: generation)
            try await eventually("the replacement applies explicit options") {
                engine.queue.sync { engine.currentGeneration == generation && engine.hasPlaybackStarted }
            }
            engine.queue.sync {
                if generation == 1 {
                    engine.setPropertyImmediatelyOrDefer("file-local-options/demuxer-readahead-secs", to: "4")
                    engine.setPropertyImmediatelyOrDefer("file-local-options/hls-bitrate", to: "300000")
                    #expect(engine.getDouble("demuxer-readahead-secs") == 4)
                    #expect(engine.getInt64("hls-bitrate") == 300_000)
                    engine.setPropertyImmediatelyOrDefer("demuxer-readahead-secs", to: "17")
                    engine.setPropertyImmediatelyOrDefer("hls-bitrate", to: "500000")
                }
                #expect(engine.getDouble("demuxer-readahead-secs") == 17)
                #expect(engine.getInt64("hls-bitrate") == 500_000)
            }
        }
    }

    @Test(arguments: [false, true], [Duration.zero, .seconds(1)])
    func `initial cache pause retains startup target until filled`(paused: Bool, initial: Duration) async throws {
        let bytesPerSecond: Int64 = 48000 * 2 * 2
        let stream = SyntheticCacheStream(length: bytesPerSecond * 60, deliveryBytesPerSecond: Double(bytesPerSecond * 4))
        let engine = MPVSession(configuration: .init(
            additionalOptions: [
                "ao": "null",
                "demuxer": "rawaudio",
                "demuxer-rawaudio-channels": "stereo",
                "demuxer-rawaudio-format": "s16le",
                "demuxer-rawaudio-rate": "48000",
            ],
            automaticallyPlays: !paused,
            cache: .init(mode: .enabled, seekBufferDuration: .seconds(1.5)),
            initialBufferDuration: initial,
            rebufferDuration: .milliseconds(250)
        )) { _ in }
        defer {
            engine.shutdownSynchronously()
            withExtendedLifetime(stream) {}
        }
        try engine.queue.sync {
            engine.createHandle()
            let handle = try #require(engine.handle)
            try #require(mpv_stream_cb_add_ro(
                handle,
                "bufferpolicy",
                Unmanaged.passUnretained(stream).toOpaque(),
                SyntheticCacheStream.open
            ) >= 0)
        }

        for generation in UInt64(1) ... 2 {
            try engine.load(
                #require(URL(string: "bufferpolicy://audio")),
                playAutomatically: !paused,
                startTime: nil,
                generation: generation
            )
            try await eventually("initial playback restart before cache completion", pollInterval: .milliseconds(5)) {
                try engine.queue.sync {
                    try #require(engine.fatalPlaybackError == nil)
                    return engine.currentGeneration == generation && engine.hasPlaybackStarted
                }
            }

            if initial > .zero {
                engine.queue.sync {
                    #expect(engine.getFlag("paused-for-cache") == true)
                    #expect(engine.latestSnapshot.buffer.progress < 1)
                    #expect(engine.isInitialBufferingPending)
                    #expect(engine.getDouble("cache-pause-wait") == initial.seconds)
                }
            }

            try await eventually("initial fill enables recovery policy") {
                engine.queue.sync {
                    !engine.isInitialBufferingPending && engine.getFlag("paused-for-cache") == false
                        && engine.getDouble("cache-pause-wait") == 0.25
                }
            }
            engine.queue.sync { #expect(engine.isPaused == paused) }

            engine.seek(to: .seconds(30))
            try await eventually("uncached seek starts with its own fill target", pollInterval: .milliseconds(5)) {
                engine.queue.sync {
                    engine.getDouble("cache-pause-wait") == 1.5 && engine.getFlag("paused-for-cache") == true
                }
            }
            try await eventually("uncached seek restores the recovery target after filling") {
                engine.queue.sync {
                    !engine.isSeeking && engine.getFlag("paused-for-cache") == false
                        && abs(engine.lastPosition.seconds - 30) < 0.2
                        && engine.getDouble("cache-pause-wait") == 0.25
                }
            }
            let stalls = engine.snapshot.diagnostics.stalls.total.count
            #expect(stalls == 0)
        }
    }

    @Test(arguments: [false, true])
    func `adaptive read ahead only responds to cache stalls and respects native overrides`(global: Bool) async throws {
        let engine = MPVSession(configuration: .init(
            additionalOptions: ["ao": "null", "vid": "no"],
            automaticallyPlays: false,
            cache: .init(mode: .enabled, maximumAdaptiveReadAhead: .seconds(30))
        )) { _ in }
        defer { engine.shutdownSynchronously() }
        for generation in UInt64(1) ... 2 {
            engine.load(TestPaths.baselineMedia, playAutomatically: false, startTime: nil, generation: generation)
            try await eventually("adaptive source ready") {
                engine.queue.sync { engine.currentGeneration == generation && engine.hasPlaybackStarted }
            }
            engine.queue.sync {
                // Drive the observed native wait signals in a deterministic order.
                engine.isPaused = false
                engine.refreshState()
                if global && generation == 2 {
                    #expect(engine.getDouble("cache-secs") == 6)
                    engine.isPaused = true
                    return
                }
                #expect(engine.getDouble("cache-secs") == 10)
                engine.isWaitingForAudioOutput = true
                engine.refreshState()
                #expect(engine.getDouble("cache-secs") == 10)
                engine.isPausedForCache = true
                engine.refreshState()
                #expect(engine.getDouble("cache-secs") == 15)
                engine.isWaitingForAudioOutput = false
                engine.refreshState()
                #expect(engine.getDouble("cache-secs") == 15)
                engine.isPausedForCache = false
                engine.refreshState()
                engine.setPropertyImmediatelyOrDefer(global ? "cache-secs" : "file-local-options/cache-secs", to: "6")
                engine.isPausedForCache = true
                engine.refreshState()
                #expect(engine.getDouble("cache-secs") == 6)
                engine.isPaused = true
                engine.isPausedForCache = false
                engine.refreshState()
            }
        }
    }

    @Test(arguments: [Duration.zero, .seconds(3)])
    func `startup and recovery targets are independent across seeks and replacement loads`(initial: Duration) async throws {
        let engine = MPVSession(configuration: .init(
            additionalOptions: ["ao": "null"],
            automaticallyPlays: false,
            cache: .init(mode: .enabled),
            initialBufferDuration: initial,
            rebufferDuration: .milliseconds(250)
        )) { _ in }
        defer { engine.shutdownSynchronously() }

        for generation in UInt64(1) ... 2 {
            engine.load(TestPaths.baselineMedia, playAutomatically: false, startTime: nil, generation: generation)
            try await eventually("new source held before decoder startup") {
                try engine.queue.sync {
                    try #require(engine.fatalPlaybackError == nil)
                    return engine.currentGeneration == generation && engine.pendingPreloadHookID != nil
                }
            }

            engine.queue.sync {
                #expect(engine.getDouble("cache-pause-wait") == initial.seconds)
                #expect(engine.getFlag("cache-pause-initial") == (initial > .zero))
            }

            // Disable video to release discovery without needing a display.
            engine.setProperty("vid", to: "no")
            try await eventually("first restart installs the recovery policy") {
                try engine.queue.sync {
                    try #require(engine.fatalPlaybackError == nil)
                    return engine.hasPlaybackStarted && engine.getDouble("cache-pause-wait") == 0.25
                        && engine.getFlag("cache-pause-initial") == true
                }
            }

            engine.seek(to: .milliseconds(500))
            try await eventually("paused seek resumes with the recovery target") {
                engine.queue.sync {
                    !engine.isSeeking && abs(engine.lastPosition.seconds - 0.5) < 0.1
                        && engine.getDouble("cache-pause-wait") == 0.25
                }
            }
        }
    }

    @Test
    func `native buffer overrides remain authoritative across startup and recovery`() async throws {
        let engine = MPVSession(configuration: .init(
            additionalOptions: ["ao": "null", "vid": "no", "cache-pause-wait": "2", "cache-pause-initial": "no"],
            automaticallyPlays: false,
            initialBufferDuration: .zero,
            rebufferDuration: .milliseconds(250)
        )) { _ in }
        defer { engine.shutdownSynchronously() }

        for generation in UInt64(1) ... 2 {
            engine.load(TestPaths.baselineMedia, playAutomatically: false, startTime: nil, generation: generation)
            try await eventually("native override source restarted") {
                try engine.queue.sync {
                    try #require(engine.fatalPlaybackError == nil)
                    return engine.currentGeneration == generation && engine.hasPlaybackStarted
                }
            }

            engine.queue.sync {
                #expect(engine.getDouble("cache-pause-wait") == (generation == 1 ? 2 : 4))
                #expect(engine.getFlag("cache-pause-initial") == false)
            }

            if generation == 1 {
                engine.setProperty("cache-pause-wait", to: "4")
                try await eventually("runtime override applied") {
                    engine.queue.sync { engine.getDouble("cache-pause-wait") == 4 }
                }
            }
        }
    }

    @Test(arguments: ["command", "options-command", "file-local-command", "file-local-property"])
    func `runtime overrides retain their native scope across policy transitions and replacement loads`(mutation: String) async throws {
        let engine = MPVSession(configuration: .init(
            additionalOptions: ["ao": "null", "vid": "no"],
            automaticallyPlays: false,
            initialBufferDuration: .seconds(3),
            rebufferDuration: .milliseconds(250)
        )) { _ in }
        defer { engine.shutdownSynchronously() }

        engine.load(TestPaths.baselineMedia, playAutomatically: false, startTime: nil, generation: 1)
        try await eventually("runtime override source started") {
            try engine.queue.sync {
                try #require(engine.fatalPlaybackError == nil)
                return engine.hasPlaybackStarted
            }
        }

        let fileLocal = mutation.hasPrefix("file-local")
        let prefix = fileLocal ? "file-local-options/" : mutation == "options-command" ? "options/" : ""

        if !fileLocal {
            // A later raw command must supersede an earlier property API value.
            engine.setProperty("cache-pause-wait", to: "2")
        }

        for (name, value) in [("cache-pause-wait", "4"), ("cache-pause-initial", "no")] {
            if mutation == "file-local-property" {
                engine.setProperty(prefix + name, to: value)
            } else {
                engine.performCommand("set", arguments: [prefix + name, value])
            }
        }

        try await eventually("runtime override applied") {
            engine.queue.sync { engine.getDouble("cache-pause-wait") == 4 && engine.getFlag("cache-pause-initial") == false }
        }

        engine.queue.sync {
            for phase in [MPVSession.BufferingPhase.initial, .seek, .playback] {
                engine.applyBufferingPolicy(phase)
                #expect(engine.getDouble("cache-pause-wait") == 4)
                #expect(engine.getFlag("cache-pause-initial") == false)
            }
        }

        engine.load(TestPaths.baselineMedia, playAutomatically: false, startTime: nil, generation: 2)
        try await eventually("replacement source finishes initial buffering") {
            try engine.queue.sync {
                try #require(engine.fatalPlaybackError == nil)
                return engine.currentGeneration == 2 && engine.hasPlaybackStarted && !engine.isInitialBufferingPending
            }
        }

        engine.queue.sync {
            #expect(engine.lifecycleDiagnostics.handlesCreated == 1)
            #expect(engine.getDouble("cache-pause-wait") == (fileLocal ? 0.25 : 4))
            #expect(engine.getFlag("cache-pause-initial") == fileLocal)
        }
    }

    /// The audio reader takes all of a new cached range and waits for more. A video packet then joins the
    /// range to a later one that fills the cache, so nothing else is read that would wake the reader.
    @Test
    func `playback goes on from one cached range into the next with a full cache`() async throws {
        let stream = try SyntheticCacheStream(contents: Data(contentsOf: TestPaths.baselineMedia), deliveryBytesPerSecond: 400_000)
        let session = try NativePlaybackSession(options: [
            "audio": "auto",
            "audio-buffer": "2",
            "cache": "yes",
            "cache-secs": "3",
            "start": "4",
        ])
        defer {
            session.close()
            withExtendedLifetime(stream) {}
        }
        try session.registerStream(
            protocol: "joinedranges",
            userData: Unmanaged.passUnretained(stream).toOpaque(),
            open: SyntheticCacheStream.open
        )
        try await session.load(#require(URL(string: "joinedranges://video")))
        try await eventually("the cache is full from 4 s on") {
            session.property("demuxer-cache-state")?.mapValue?["idle"]?.boolValue == true
        }

        try session.command(["seek", "2.5", "absolute+exact"])
        try session.command(["set", "pause", "no"])
        try await eventually("playback goes past the join") {
            (session.property("time-pos")?.doubleValue ?? 0) > 4.8
        }
    }

    /// The output's queue takes audio from the demuxer long before it is heard. That audio still plays
    /// next, so it counts toward the time that must be buffered before a start.
    @Test
    func `audio waiting in the output counts as buffered`() async throws {
        let stream = SyntheticCacheStream(length: 192_000 * 60)
        stream.hold(at: 192_000 * 43 / 2)
        let session = try rawAudioSession(stream, options: ["audio-buffer": "1.2", "start": "20"])
        defer {
            stream.release()
            session.close()
            withExtendedLifetime(stream) {}
        }
        try session.command(["loadfile", "heldaudio://audio"])

        // 1.5 s have arrived. The output takes 1.2 s of them and leaves the demuxer 0.3 s.
        try await eventually("playback starts from what has arrived") {
            (session.property("time-pos")?.doubleValue ?? 0) > 20.3
        }
        #expect(stream.isWaiting)
    }

    /// After an underrun an output that can't tell when it has enough waits for a full queue, here 2 s.
    /// What it holds doesn't play before that, so playback can't go on from it either.
    @Test
    func `buffering after a stall ends when the output starts again`() async throws {
        // Delivered at one and a half times the playback speed: a full queue takes over a second.
        let stream = SyntheticCacheStream(length: 192_000 * 60, deliveryBytesPerSecond: 192_000 * 1.5)
        stream.hold(at: 192_000 * 4)
        let session = try rawAudioSession(stream, options: ["audio-buffer": "2"])
        defer {
            stream.release()
            session.close()
            withExtendedLifetime(stream) {}
        }
        try session.command(["loadfile", "heldaudio://audio"])
        try await eventually("audio runs dry", timeout: .seconds(15)) {
            session.property("paused-for-cache")?.boolValue == true && (session.property("time-pos")?.doubleValue ?? 0) > 3
        }
        #expect(stream.isWaiting)
        try await Task.sleep(for: .milliseconds(300))
        let stopped = try #require(session.property("time-pos")?.doubleValue)

        stream.release()
        try await eventually("buffering ends") { session.property("paused-for-cache")?.boolValue == false }
        try await Task.sleep(for: .milliseconds(200))
        #expect(try #require(session.property("time-pos")?.doubleValue) > stopped + 0.1)
    }

    /// Plays 192,000 bytes a second of silence from `heldaudio://`, with a second of buffering before every start.
    private func rawAudioSession(_ stream: SyntheticCacheStream, options: [String: String]) throws -> NativePlaybackSession {
        let session = try NativePlaybackSession(options: [
            "audio": "auto",
            "cache": "yes",
            "cache-pause-initial": "yes",
            "cache-pause-wait": "1",
            "demuxer": "rawaudio",
            "demuxer-rawaudio-channels": "stereo",
            "demuxer-rawaudio-format": "s16le",
            "demuxer-rawaudio-rate": "48000",
            "pause": "no",
        ].merging(options) { _, new in new })
        try session.registerStream(
            protocol: "heldaudio",
            userData: Unmanaged.passUnretained(stream).toOpaque(),
            open: SyntheticCacheStream.open
        )
        return session
    }
}

#if os(macOS)
import Foundation
import Libmpv
@testable import MPVCore
@testable import MPVUI
import ObjectiveC
import Testing

/// An audio output that was emptied, by a load or a seek, starts by itself and says when its first sample is heard. The
/// picture waits for that and starts with it.
@Suite(.tags(.integration, .nativePatch), .serialized)
@MainActor
struct MPVSoundStartTests {

    /// Silent.
    private let sound = ["audio": "1", "ao": "avfoundation", "volume": "0"]
    private let step = 1.0 / 15

    @Test(arguments: ["load", "seek", "seek in a pause", "audio track in a pause"])
    func `the picture starts when the sound does`(after change: String) async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let tap = VideoRendererTap(screen.video)
        defer { tap.remove() }
        let session = try screen.session(options: sound.merging(["pause": "no"]) { $1 })
        defer { session.close() }
        AudioStarts.record()
        defer { AudioStarts.end() }

        try await session.load(TestPaths.multitrackMedia)
        if change != "load" {
            try await eventually("playback") { position(session) > 1 }
            if change.contains("pause") {
                try await pause(session)
            }
            AudioStarts.record()
            if change.contains("seek") {
                try await seek(session, to: 5)
            } else {
                try session.command(["set", "aid", "2"])
                try await eventually("the new track") { session.property("audio-codec-name")?.stringValue == "opus" }
                try await Task.sleep(for: .milliseconds(300))
            }
        }
        let from = position(session)
        let stopped = tap.clock
        if change.contains("pause") {
            #expect(AudioStarts.last == nil, "Nothing starts during the pause")
            try session.command(["set", "pause", "no"])
        }
        try await eventually("playback") { position(session) > (change == "load" ? 0 : from) + 0.5 }

        let start = try #require(AudioStarts.begun, "The output wasn't given a time")
        if change.contains("track") {
            #expect(abs(VideoRendererTap.now - (tap.clock - stopped) - start) < 0.005)
        } else {
            // The first frame may come again while the clock is still to be held, and stays for its own time.
            let frames = tap.frames.dropFirst(tap.flushes.last ?? 0)
            let first = try #require(frames.first)
            let next = try #require(frames.first { $0.time > first.time + step * 0.9 })
            let last = try #require(frames.last)
            let shown = try #require(last.due) - (last.time - next.time) - step
            #expect(abs(shown - start) < 0.005, "\(shown - start) s after the sound")
        }
        let origin = change == "load" ? 0 : change.contains("seek") ? 5 : from
        try await expectOnTime(session, from: origin, since: start)
        #expect(try abs(#require(session.property("avsync")?.doubleValue)) < 0.02)
    }

    /// The output is told to start and doesn't for now, and something else happens.
    @Test(arguments: [
        "pause",
        "seek",
        "seek in a pause",
        "another track",
        "no track",
        "reload",
        "flush",
        "failure",
        "volume",
        "speed",
        "given time",
        "another file",
    ])
    func `a change while the sound is on its way is taken at once`(change: String) async throws {
        let failing = change == "failure" ? FailingAudioRenderers() : nil
        defer { failing?.remove() }
        let audio = AudioRendererTap()
        defer { audio.remove() }
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let tap = VideoRendererTap(screen.video)
        defer { tap.remove() }
        let session = try screen.session(options: sound)
        defer { session.close() }
        AudioStarts.record()
        defer { AudioStarts.end() }
        try await wait(session, at: 3)
        let flushes = audio.flushes.count

        var target = 3.0
        switch change {
        case "pause":
            try session.command(["set", "pause", "yes"])
            #expect(!AudioStarts.isHolding, "The output is told to stay")
            try await Task.sleep(for: .milliseconds(300))
            #expect(abs(position(session) - 3) < 0.001)
            #expect(!tap.isRunning)
            #expect(audio.flushes.count == flushes, "What was read stays")
            try session.command(["set", "pause", "no"])

        case "seek":
            target = 8
            try session.command(["seek", "8", "absolute+exact"])

        case "seek in a pause":
            target = 8
            try session.command(["set", "pause", "yes"])
            try await seek(session, to: 8)
            #expect(!AudioStarts.isHolding)
            #expect(!tap.isRunning)
            try session.command(["set", "pause", "no"])

        case "another track":
            try session.command(["set", "aid", "2"])

        case "no track":
            try session.command(["set", "aid", "no"])

        case "reload":
            try session.command(["ao-reload"])

        case "flush":
            audio.reportFlush()

        case "failure":
            failing?.failLatest()

        case "volume":
            // It is in the samples, which are read again. Still too low to hear.
            try session.command(["set", "volume", "1"])

        case "speed":
            try session.command(["set", "speed", "1.5"])
            AudioStarts.release()

        case "given time":
            try session.command(["set", "pause", "yes"])
            try session.command(["set", "unpause-host-time", String(Int64((VideoRendererTap.now + 0.5) * 1e9))])
            try session.command(["set", "pause", "no"])

        default:
            target = 0
            try await session.load(TestPaths.multitrackMedia)
        }
        try await eventually("playback goes on", timeout: .seconds(4)) {
            let now = position(session)
            return now > target + 0.5 && now < target + 3
        }
        // An output that is gone isn't told anything any more.
        #expect(!AudioStarts.isHolding || change.contains("track"))

        let picture = try await session.watchPicture(for: 1)
        #expect(picture.longestStand < 0.2)
        let speed = change == "speed" ? 1.5 : 1
        #expect(abs(picture.drift - (speed - 1)) < 0.1, "\(picture)")
        if change != "no track" {
            #expect(try abs(#require(session.property("audio-pts")?.doubleValue) - position(session)) < 0.1)
            #expect(try abs(#require(session.property("avsync")?.doubleValue)) < 0.05)
        }
    }

    /// At every stage of a real start: before the output runs, once it runs, and once it is heard.
    @Test(arguments: [0, 10, 20, 30, 40, 60, 80, 100, 130])
    func `a pause at any moment of a start keeps picture and sound together`(milliseconds: Int) async throws {
        let audio = AudioRendererTap()
        defer { audio.remove() }
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let session = try screen.session(options: sound)
        defer { session.close() }
        try await session.load(TestPaths.multitrackMedia)

        for target in [3.0, 6, 9] {
            try await seek(session, to: target)
            try session.command(["set", "pause", "no"])
            try await Task.sleep(for: .milliseconds(milliseconds))
            try session.command(["set", "pause", "yes"])
            try await Task.sleep(for: .milliseconds(200))
            let stopped = position(session)
            #expect(stopped > target - 0.001 && stopped < target + 0.2, "\(stopped)")
            #expect(audio.isStopped)
            try await Task.sleep(for: .milliseconds(100))
            #expect(position(session) == stopped)

            try session.command(["set", "pause", "no"])
            try await eventually("playback goes on", timeout: .seconds(2)) { position(session) > stopped + 0.5 }
            #expect(try abs(#require(session.property("avsync")?.doubleValue)) < 0.02)
            #expect(try abs(#require(session.property("audio-pts")?.doubleValue) - position(session)) < 0.05)
            try await pause(session)
        }
    }

    /// Play, pause and play again, all of it during one start.
    @Test(arguments: [0, 30, 60, 90, 120], [0, 40])
    func `a quick pause during a start keeps picture and sound together`(after: Int, long: Int) async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let session = try screen.session(options: sound)
        defer { session.close() }
        try await session.load(TestPaths.multitrackMedia)

        for target in [3.0, 6] {
            try await seek(session, to: target)
            try session.command(["set", "pause", "no"])
            try await Task.sleep(for: .milliseconds(after))
            try session.command(["set", "pause", "yes"])
            try await Task.sleep(for: .milliseconds(long))
            try session.command(["set", "pause", "no"])
            try await eventually("playback goes on", timeout: .seconds(1.5)) { position(session) > target + 0.5 }
            #expect(try abs(#require(session.property("avsync")?.doubleValue)) < 0.02)
            #expect(try abs(#require(session.property("audio-pts")?.doubleValue) - position(session)) < 0.05)
            try await pause(session)
        }
    }

    /// The wait ends with the file: the next one has no sound to wait for, and is held for its frames.
    @Test
    func `the next file starts with frames ready`() async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let tap = VideoRendererTap(screen.video)
        defer { tap.remove() }
        let session = try screen.session(options: sound)
        defer { session.close() }
        AudioStarts.record()
        defer { AudioStarts.end() }
        try await wait(session, at: 3)

        try await session.load(TestPaths.testMedia("subtitles-none.mkv"))
        try await eventually("playback", timeout: .seconds(4)) { position(session) > 0.5 && position(session) < 2 }
        // The first frame comes before the hold, and shows at once.
        let frames = tap.frames.dropFirst((tap.flushes.last ?? 0) + 1)
        let early = frames.prefix { $0.notice == nil }
        #expect(!early.isEmpty, "Frames wait in the layer while its clock stands")
        #expect(frames.dropFirst(early.count).allSatisfy { $0.notice ?? 0 > 0 }, "No frame is late")
    }

    @Test(arguments: ["stop", "quit"])
    func `closing doesn't wait for the sound`(how: String) async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let session = try screen.session(options: sound)
        var isOpen = true
        defer {
            if isOpen {
                session.close()
            }
        }
        AudioStarts.record()
        defer { AudioStarts.end() }
        try await wait(session, at: 3)

        let begin = ContinuousClock.now
        if how == "stop" {
            try session.command(["stop"])
            try await eventually("the stop", timeout: .seconds(1)) { session.property("idle-active")?.boolValue == true }
        } else {
            isOpen = false
            session.close()
        }
        #expect(begin.duration(to: .now) < .seconds(1))
        // What is still to come from the system finds nothing.
        AudioStarts.release()
        try await Task.sleep(for: .milliseconds(100))
    }

    /// The film's second track ends at 6.005 s, and its picture at 20 s.
    @Test(arguments: [0.2, 0.05, 0.01, -1])
    func `the picture starts with little or no sound left`(rest: Double) async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let session = try screen.session(options: sound.merging(["audio": "2"]) { $1 })
        defer { session.close() }
        try await session.load(TestPaths.testMedia("multitrack-uneven.mkv"))
        try await seek(session, to: 6.005 - rest)

        try session.command(["set", "pause", "no"])
        try await eventually("playback", timeout: .seconds(2)) { position(session) > 6.005 - rest + 0.8 }
        let picture = try await session.watchPicture(for: 1)
        #expect(picture.longestStand < 0.2)
        #expect(abs(picture.drift) < 0.1)
    }

    /// Every frame is with the output by then, and all of the sound is read.
    @Test(arguments: [0.4, 0.1])
    func `the end of a film plays after a seek in a pause`(rest: Double) async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let session = try screen.session(options: sound)
        defer { session.close() }
        try await session.load(TestPaths.testMedia("multitrack-uneven.mkv"))
        try await seek(session, to: 20 - rest)

        AudioStarts.record()
        defer { AudioStarts.end() }
        try session.command(["set", "pause", "no"])
        // Once every frame is with the output, the picture counts as over and doesn't wait: the sound starts at once.
        if rest > 0.2 {
            try await eventually("the sound's own start", timeout: .seconds(0.35)) { AudioStarts.begun != nil }
        }
        try await eventually("the end", timeout: .seconds(2)) { session.property("eof-reached")?.boolValue == true }
    }

    /// The film's third track goes on at 12.037 s after a gap. The picture starts that much before the sound is heard.
    @Test(arguments: ["load", "seek"], [1.0, 1.5])
    func `sound that begins later comes in time`(start: String, speed: Double) async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let tap = VideoRendererTap(screen.video)
        defer { tap.remove() }
        let session = try screen.session(options: sound.merging([
            "audio": "3",
            "speed": String(speed),
            "start": start == "load" ? "11.8" : "13",
        ]) { $1 })
        defer { session.close() }
        AudioStarts.record()
        defer { AudioStarts.end() }
        try await session.load(TestPaths.testMedia("multitrack-uneven.mkv"))
        try await Task.sleep(for: .milliseconds(500))
        if start == "seek" {
            try await seek(session, to: 11.8)
        }
        let from = position(session)
        try session.command(["set", "pause", "no"])
        try await eventually("the sound") { session.property("audio-pts")?.doubleValue ?? 0 > 12.3 }

        let begun = try #require(AudioStarts.begun, "The output wasn't given a time")
        try await expectOnTime(session, from: from, since: begun, speed: speed)
        #expect(try abs(#require(session.property("avsync")?.doubleValue)) < 0.02)
        #expect(try abs(#require(session.property("total-avsync-change")?.doubleValue)) < 0.02)
    }

    /// The output is watched while it is waited for as while it plays, and one whose clock never runs is opened again.
    @Test
    func `an output that never starts is replaced`() async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let session = try screen.session(options: sound)
        defer { session.close() }
        AudioStarts.record()
        defer { AudioStarts.end() }
        try await wait(session, at: 3)

        try await eventually("a new output", timeout: .seconds(15)) { position(session) > 3.5 }
        #expect(position(session) < 4)
        #expect(!AudioStarts.isHolding)
        #expect(try abs(#require(session.property("avsync")?.doubleValue)) < 0.02)
    }

    /// The system's word only makes it quicker: the output is looked at regularly too.
    @Test
    func `a start is noticed without the system's word`() async throws {
        let observer = try #require(NSClassFromString("AVObserver"))
        let method = try #require(class_getInstanceMethod(observer, NSSelectorFromString("clockChanged:")))
        let nothing: @convention(block) (AnyObject, AnyObject) -> Void = { _, _ in }
        let original = method_setImplementation(method, imp_implementationWithBlock(nothing))
        defer { method_setImplementation(method, original) }
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let session = try screen.session(options: sound)
        defer { session.close() }
        try await session.load(TestPaths.multitrackMedia)

        for target in [3.0, 6, 9] {
            try await seek(session, to: target)
            AudioStarts.record()
            defer { AudioStarts.end() }
            try session.command(["set", "pause", "no"])
            try await eventually("playback", timeout: .seconds(1)) { position(session) > target + 0.3 }
            let start = try #require(AudioStarts.begun)
            try await expectOnTime(session, from: target, since: start)
            #expect(try abs(#require(session.property("avsync")?.doubleValue)) < 0.02)
            try await pause(session)
        }
    }

    // MARK: - Helpers

    /// Plays from a seek in a pause, up to where the output is told to start and doesn't.
    private func wait(_ session: NativePlaybackSession, at target: Double) async throws {
        try await session.load(TestPaths.multitrackMedia)
        try await seek(session, to: target)
        AudioStarts.hold()
        try session.command(["set", "pause", "no"])
        try await eventually("the output's start") { AudioStarts.isHolding }
        try await Task.sleep(for: .milliseconds(150))
        #expect(abs(position(session) - target) < 0.001, "The picture waits")
    }

    private func seek(_ session: NativePlaybackSession, to target: Double) async throws {
        try session.command(["seek", String(target), "absolute+exact"])
        try await eventually("the seek") {
            session.property("seeking")?.boolValue == false && abs(position(session) - target) < step
        }
        try await Task.sleep(for: .milliseconds(200))
    }

    private func pause(_ session: NativePlaybackSession) async throws {
        try session.command(["set", "pause", "yes"])
        try await eventually("the pause") { session.property("core-idle")?.boolValue == true }
        try await Task.sleep(for: .milliseconds(200))
    }

    private func position(_ session: NativePlaybackSession) -> Double {
        session.property("time-pos/full")?.doubleValue ?? -1
    }

    /// The position is a reading that is up to a frame old, so the newest of some tells.
    private func expectOnTime(
        _ session: NativePlaybackSession,
        from origin: Double,
        since start: Double,
        speed: Double = 1
    ) async throws {
        var late: [Double] = []
        for _ in 0 ..< 20 {
            let asked = VideoRendererTap.now
            let position = position(session)
            if VideoRendererTap.now - asked < 0.002 {
                late.append(origin + (asked - start) * speed - position)
            }
            try await Task.sleep(for: .milliseconds(13))
        }
        #expect(try abs(#require(late.min())) < 0.006, "\(late)")
    }
}
#endif

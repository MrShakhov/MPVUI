#if os(macOS)
import Foundation
import Libmpv
@testable import MPVCore
@testable import MPVUI
import Testing

/// The Apple TV's presentation, which stamps frames with the host clock, driven on the Mac.
@Suite(.tags(.integration, .nativePatch), .serialized)
@MainActor
struct MPVHostPresentationTests {

    /// Silent.
    private let sound = ["audio": "auto", "ao": "avfoundation", "volume": "0"]

    /// Frames wait in the renderer for the resume meanwhile, and the picture mustn't move on to them.
    @Test(
        .enabled(if: HostPresentationScreen.isOn, "Reads what the screen shows, so it needs one that is on and unlocked."),
        arguments: ["host", "media"],
        ["pause", "playback-hold"]
    )
    func `a subtitle change while playback stands still shows at once`(presentation: String, stop: String) async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let session = try screen.session(options: [
            "avfoundation-presentation": presentation,
            "sid": "2",
            "sub-visibility": "no",
            "start": "1.5",
        ])
        defer { session.close() }
        try await play(session, until: 1.8, then: stop)

        let picture = try #require(screen.picture)
        let position = session.property("time-pos")?.doubleValue
        for _ in 0 ..< 2 {
            #expect(screen.subtitlePixels <= 0)
            try session.command(["set", "sub-visibility", "yes"])
            try await eventually("the subtitle shows", timeout: .seconds(1)) { screen.subtitlePixels > 0 }
            try session.command(["set", "sub-visibility", "no"])
            try await eventually("the subtitle goes", timeout: .seconds(1)) { screen.subtitlePixels <= 0 }
        }
        #expect(screen.picture == picture)
        #expect(session.property("time-pos")?.doubleValue == position)

        try session.command(["set", "sub-visibility", "yes"])
        try await eventually("the subtitle shows", timeout: .seconds(1)) { screen.subtitlePixels > 0 }
        try session.command(["set", stop, "no"])
        for _ in 0 ..< 20 {
            try await Task.sleep(for: .milliseconds(10))
            #expect(screen.subtitlePixels > 0)
        }
        try await eventually("the picture moves on") { screen.picture != picture }
    }

    /// The cue lasts from 1 s to 4 s, and the frames queued for the resume reach past its start or its end. The output
    /// tells the subtitle layer when to change, which it can do with the screen locked too.
    @Test(arguments: [1.0, 4], ["pause", "playback-hold"])
    func `a subtitle changed while playback stands still keeps its time`(edge: Double, stop: String) async throws {
        let isStart = edge == 1
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let tap = VideoRendererTap(screen.subtitles)
        defer { tap.remove() }
        let session = try screen.session(options: [
            "sid": "2",
            "sub-visibility": isStart ? "no" : "yes",
            "start": "\(edge - 0.6)",
            "avfoundation-queue-lead-ms": "500",
        ])
        defer { session.close() }
        try await play(session, until: edge - 0.25, then: stop)
        try await Task.sleep(for: .milliseconds(100))
        let position = try #require(session.property("time-pos")?.doubleValue)
        try #require(position < edge)
        let stopped = tap.clock

        if !isStart {
            let before = tap.frames.count
            try session.command(["set", "sub-visibility", "no"])
            try await eventually("the subtitle goes", timeout: .seconds(1)) { tap.frames.count > before }
        }
        let before = tap.frames.count
        try session.command(["set", "sub-visibility", "yes"])
        try await Task.sleep(for: .milliseconds(300))
        try session.command(["set", stop, "no"])
        try await eventually("playback goes on") { session.property("time-pos")?.doubleValue ?? 0 > edge + 0.1 }

        // One for the frame on screen, one for the edge.
        let frames = tap.frames[before...]
        try #require(frames.map(\.isDrawn) == [!isStart, isStart], "\(frames)")
        let times = frames.map { position + $0.time - stopped }
        #expect(abs(times[0] - position) < 0.001, "\(times)")
        #expect(abs(times[1] - edge) < 0.02, "\(times)")
    }

    /// The only subtitle track, so no other keeps the reading going. Its cues start at 2.5 s and 4 s, the second not
    /// read yet.
    @Test(.enabled(if: HostPresentationScreen.isOn, "Reads what the screen shows, so it needs one that is on and unlocked."))
    func `a delay changed twice while paused shows the cue of each`() async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let session = try screen.session(options: ["sid": "1", "start": "2.2"])
        defer { session.close() }
        try await session.load(TestPaths.testMedia("subtitles-ascii.mkv"))
        try await eventually("a picture") { screen.picture != nil }
        try await Task.sleep(for: .milliseconds(200))
        #expect(screen.subtitlePixels <= 0)
        for delay in ["-0.5", "-2.5"] {
            try session.command(["set", "sub-delay", delay])
            try await eventually("the subtitle shows", timeout: .seconds(2)) { screen.subtitlePixels > 0 }
            try session.command(["set", "sub-delay", "0"])
            try await eventually("the subtitle goes", timeout: .seconds(2)) { screen.subtitlePixels <= 0 }
        }
    }

    /// Its packets have to be read again, which takes a while over a network.
    @Test(
        .enabled(if: HostPresentationScreen.isOn, "Reads what the screen shows, so it needs one that is on and unlocked."),
        arguments: ["while paused", "while paused, in the middle of a read", "after a short resume"]
    )
    func `an embedded subtitle selected while paused shows once it arrives`(when: String) async throws {
        // Slow enough to be held halfway, and with no other subtitle track, which would keep the reading going.
        let isReading = when.contains("read")
        let file = try isReading ? TestPaths.testMedia("codecs-mov-text.mp4") : TestPaths.multitrackMedia
        let stream = try SyntheticCacheStream(
            contents: Data(contentsOf: file),
            deliveryBytesPerSecond: isReading ? 60000 : nil
        )
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let session = try screen.session(options: [
            "sid": "no",
            "start": "1.5",
            "cache": "yes",
            "stream-buffer-size": "4096",
        ])
        defer {
            stream.release()
            session.close()
            withExtendedLifetime(stream) {}
        }
        try session.registerStream(
            protocol: "testvideo",
            userData: Unmanaged.passUnretained(stream).toOpaque(),
            open: SyntheticCacheStream.open
        )
        try await session.load(#require(URL(string: "testvideo://stream")))
        try await eventually("a picture") { screen.picture != nil }

        stream.hold(at: 0)
        if isReading {
            try await eventually("the demuxer waits for data") { stream.isWaiting }
        }
        try session.command(["set", "sid", isReading ? "1" : "2"])
        try await eventually("the packets are read again") { stream.isWaiting }
        if when.contains("resume") {
            try session.command(["set", "pause", "no"])
            try await Task.sleep(for: .milliseconds(150))
            try session.command(["set", "pause", "yes"])
        }
        try await Task.sleep(for: .milliseconds(200))
        #expect(screen.subtitlePixels <= 0)

        stream.release()
        try await eventually("the subtitle shows", timeout: .seconds(3)) { screen.subtitlePixels > 0 }
    }

    /// The sound takes longer to stop, and the picture mustn't run on meanwhile.
    @Test(arguments: ["host", "media"])
    func `a pause stops at the press and reports where the clock stands`(presentation: String) async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let tap = VideoRendererTap(screen.video)
        defer { tap.remove() }
        let session = try screen.session(options: sound.merging(["avfoundation-presentation": presentation]) { $1 })
        defer { session.close() }
        try await play(session, film(), until: 1)

        var offsets: [Double] = []
        for wait in [410, 430, 450] {
            try await Task.sleep(for: .milliseconds(wait))
            let running = tap.clock
            try session.command(["set", "pause", "yes"])
            let position = try #require(session.property("time-pos")?.doubleValue)
            #expect(session.property("core-idle")?.boolValue == true)

            let count = tap.frames.count
            try await Task.sleep(for: .milliseconds(400))
            #expect(tap.clock - running < 0.01)
            #expect(session.property("time-pos")?.doubleValue == position)
            // Those on their way at the press still come.
            let late = tap.frames[(count - 1)...].map(\.time)
            #expect(late.count <= 3 && zip(late, late.dropFirst()).allSatisfy { $0 < $1 }, "\(late)")
            #expect(tap.frames.count { $0.time > tap.clock } >= 3)
            offsets.append(position - tap.clock)
            try session.command(["set", "pause", "no"])
        }
        #expect(offsets.allSatisfy { abs($0 - offsets[0]) < 0.004 }, "\(offsets)")
    }

    /// The display takes a frame well before it shows it, and the frames that wait there need to know of the start as
    /// early.
    @Test(arguments: ["host", "media"], ["pause", "playback-hold"])
    func `a resume starts a queue lead later`(
        presentation: String,
        stop: String
    ) async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let tap = VideoRendererTap(screen.video)
        defer { tap.remove() }
        let session = try screen.session(options: ["avfoundation-presentation": presentation])
        defer { session.close() }
        try await play(session, film(), until: 1, then: stop)

        let before = tap.frames.count
        let stopped = tap.clock
        let asked = VideoRendererTap.now
        try session.command(["set", stop, "no"])
        try await eventually("frames") { tap.frames.count >= before + 8 }

        let start = VideoRendererTap.now - (tap.clock - stopped) - asked
        #expect((0.245 ..< 0.27).contains(start), "\(start)")
    }

    /// The time that the sound takes to start mustn't come out of the notice that the display gets.
    @Test(arguments: ["host", "media"])
    func `the display learns of a resume before the sound does`(presentation: String) async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let tap = VideoRendererTap(screen.video)
        defer { tap.remove() }
        let session = try screen.session(options: sound.merging(["avfoundation-presentation": presentation]) { $1 })
        defer { session.close() }
        try await play(session, film(), until: 1, then: "pause")

        AudioStarts.record(delayedBy: 0.05)
        defer { AudioStarts.end() }
        let stopped = tap.clock
        let told = Task.detached {
            while !tap.isRunning, !Task.isCancelled {
                try await Task.sleep(for: .milliseconds(1))
            }
            return VideoRendererTap.now
        }
        defer { told.cancel() }
        try session.command(["set", "pause", "no"])
        try await eventually("the start") { tap.isRunning && tap.clock > stopped + 0.1 }
        let start = VideoRendererTap.now - (tap.clock - stopped)
        let notice = try await start - told.value
        #expect(notice > 0.23, "\(notice)")
    }

    /// Pauses in milliseconds. The next one comes soon after the start, except that the first two follow at once.
    @Test(arguments: ["host", "media"], [
        ([0, 0, 300], false),
        ([0, 0, 300], true),
        ([20, 60, 100, 150, 220, 300], true),
        ([2500], true),
    ])
    func `every frame comes once and in time across pauses`(
        presentation: String,
        pauses: (lengths: [Int], hasSound: Bool)
    ) async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let tap = VideoRendererTap(screen.video)
        defer { tap.remove() }
        let session = try screen.session(options: (pauses.hasSound ? sound : [:]).merging(
            ["avfoundation-presentation": presentation]
        ) { $1 })
        defer { session.close() }
        try await play(session, film(), until: 1)

        let before = tap.frames.count
        for pause in pauses.lengths {
            try session.command(["set", "pause", "yes"])
            try await Task.sleep(for: .milliseconds(pause))
            let resumed = VideoRendererTap.now
            let stopped = tap.clock
            let next = tap.frames.first { $0.time > stopped + 0.001 }
            try session.command(["set", "pause", "no"])
            if pause > 0 {
                try await Task.sleep(for: .milliseconds(320))
                let start = VideoRendererTap.now - (tap.clock - stopped)
                let notice = try start - resumed + #require(next).time - stopped
                #expect(notice > 0.24, "\(notice) s after a pause of \(pause) ms")
            }
        }
        try await eventually("frames") { tap.frames.count >= before + 24 }

        let frames = tap.frames[before...]
        let steps = zip(frames, frames.dropFirst()).map { $1.time - $0.time }
        #expect(steps.allSatisfy { abs($0 - 1.0 / 24) < 0.006 }, "\(steps)")
        #expect(tap.flushes.allSatisfy { $0 < before }, "A flush takes the frames that wait")
        // The renderer takes fewer ahead while the display sleeps, 0.11 s of them.
        #expect(frames.allSatisfy { ($0.notice ?? 1) > 0.05 }, "\(frames.map(\.notice))")
    }

    /// What a pause leaves of the time to the next frame. Without sound to follow, nothing corrects it later. The sound
    /// takes a while to stop, and a step comes before the start that it replaces would have been. With the iPhone's timing
    /// the frames carry the file's times, so only the Apple TV's shows this.
    @Test(arguments: ["the sound goes", "a step"])
    func `frames without sound keep their times after a pause`(change: String) async throws {
        let hasSound = change == "the sound goes"
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let tap = VideoRendererTap(screen.video)
        defer { tap.remove() }
        let session = try screen.session(options: hasSound ? sound : [:])
        defer { session.close() }
        try await play(session, film(), until: 1)

        let before = tap.frames.count
        try session.command(["set", "pause", "yes"])
        try await Task.sleep(for: .milliseconds(200))
        if hasSound {
            try session.command(["set", "aid", "no"])
        } else {
            try session.command(["set", "pause", "no"])
            try session.command(["set", "pause", "yes"])
            try session.command(["frame-step"])
            try await eventually("the step", pollInterval: .milliseconds(2)) {
                session.property("pause")?.boolValue == true
            }
        }
        try session.command(["set", "pause", "no"])
        try await eventually("frames") { tap.frames.count >= before + 16 }

        let frames = tap.frames[(before - 1)...]
        let steps = zip(frames, frames.dropFirst()).map { $1.time - $0.time }
        #expect(steps.allSatisfy { abs($0 - 1.0 / 24) < 0.006 }, "\(steps)")
    }

    /// What iOS does to the renderer of an app in the background.
    @Test(arguments: ["host", "media"], [("the resume", false), ("the resume", true), ("a redraw", true)])
    func `frames that wait for the resume are handed over again when the renderer loses them`(
        presentation: String,
        loss: (next: String, isFailing: Bool)
    ) async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let tap = VideoRendererTap(screen.video)
        defer { tap.remove() }
        let session = try screen.session(options: ["avfoundation-presentation": presentation])
        defer { session.close() }
        try await play(session, film(), until: 1, then: "pause")

        let waiting = tap.frames.map(\.time).filter { $0 > tap.clock }
        try #require(waiting.count >= 3)
        let before = tap.frames.count
        tap.loseFrames(failing: loss.isFailing)
        if loss.next == "a redraw" {
            try session.command(["show-text", "text"])
            try await eventually("the frames") { tap.frames.count > before + waiting.count }
            // The one on screen comes first.
            #expect(tap.frames[before].time <= tap.clock)
        }
        try session.command(["set", "pause", "no"])
        try await eventually("new frames") { tap.frames.count >= before + 16 }

        #expect(tap.flushes.filter { $0 >= before } == [before], "It takes no frames until it is flushed")
        let times = tap.frames[before...].map(\.time)
        #expect(times.drop { $0 < waiting[0] }.starts(with: waiting), "\(times) \(waiting)")
        #expect(zip(times, times.dropFirst()).allSatisfy { abs($1 - $0 - 1.0 / 24) < 0.006 }, "\(times)")
    }

    /// The renderer takes few frames while its clock is short of the start, whatever the frame rate.
    @Test(arguments: ["host", "media"])
    func `the frames after a resume all come in time`(presentation: String) async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let tap = VideoRendererTap(screen.video)
        defer { tap.remove() }
        let session = try screen.session(options: ["avfoundation-presentation": presentation])
        defer { session.close() }
        try await play(session, TestPaths.testMedia("video-h264-120fps.mkv"), until: 0.5, then: "pause")

        let before = tap.frames.count
        try session.command(["set", "pause", "no"])
        try await eventually("frames") { tap.frames.count >= before + 16 }
        let frames = tap.frames[before ..< before + 16]
        // The first ones come before the clock runs. How far ahead the renderer takes the others
        // depends on the display: 0.11 s while it sleeps.
        #expect(frames.prefix(8).allSatisfy { ($0.notice ?? 0) > 0.2 }, "\(frames.map(\.notice))")
        #expect(frames.allSatisfy { ($0.notice ?? 0) > 0.05 }, "\(frames.map(\.notice))")
        #expect(zip(frames, frames.dropFirst()).allSatisfy { $1.time - $0.time < 0.01 }, "\(frames.map(\.time))")
    }

    /// Pressed right before a seek, Play has a wait of its own that the seek drops.
    @Test(arguments: ["load", "seek", "Play and seek", "next file"])
    func `a restart shows its first frame at once and starts a queue lead later`(start: String) async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let tap = VideoRendererTap(screen.video)
        defer { tap.remove() }
        let session = try screen.session(options: ["pause": "no"])
        defer { session.close() }
        let media = TestPaths.multitrackMedia
        if start != "load" {
            try await session.load(media)
            try await eventually("playback") { (session.property("time-pos")?.doubleValue ?? 0) > 1 }
        }
        if start.contains("Play") {
            try session.command(["set", "pause", "yes"])
            try await Task.sleep(for: .milliseconds(200))
        }
        let before = tap.frames.count
        if start.contains("Play") {
            try session.command(["set", "pause", "no"])
        }
        if start.contains("seek") {
            try session.command(["seek", "5", "absolute+exact"])
        } else {
            try await session.load(media)
        }

        // Frames from before a seek may still come first.
        var frames: [VideoRendererTap.Frame] = []
        try await eventually("frames") {
            let new = tap.frames.dropFirst(before)
            guard let shown = new.lastIndex(where: { $0.time - $0.clock < 0.05 }) else { return false }

            frames = Array(new[shown...])
            return frames.count > 8
        }
        // The first frame may come again, with its subtitles.
        let next = try #require(frames.first { $0.time - frames[0].time > 0.05 })
        // It can come just before the clock runs, so a later frame tells when it is due.
        let last = try #require(frames.last)
        let wait = try #require(last.due) - (last.time - next.time) - frames[0].enqueued
        #expect((0.28 ..< 0.34).contains(wait), "\(frames)")
        // The position starts a frame before that. A next frame that comes early runs it ahead.
        let position = try #require(session.property("time-pos")?.doubleValue) - (start.contains("seek") ? 5 : 0)
        let started = VideoRendererTap.now - position - frames[0].enqueued
        #expect(started > 0.2, "\(started)")
        // A subtitle that changes meanwhile doesn't bring a later frame forward.
        #expect(zip(frames, frames.dropFirst()).allSatisfy { $0.time <= $1.time }, "\(frames)")
    }

    @Test(arguments: ["pause", "seek"])
    func `a change before the start leaves nothing waiting`(change: String) async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let session = try screen.session(options: [:])
        defer { session.close() }
        try await play(session, until: 1, then: "pause")
        let stop = try #require(session.property("time-pos")?.doubleValue)

        // It counts as playing, and stands still.
        try session.command(["set", "pause", "no"])
        try await Task.sleep(for: .milliseconds(30))
        let position = try #require(session.property("time-pos")?.doubleValue)
        #expect(position - stop < 1.0 / 15)
        try await Task.sleep(for: .milliseconds(60))
        #expect(try abs(#require(session.property("time-pos")?.doubleValue) - position) < 0.001)
        #expect(session.property("core-idle")?.boolValue == false)

        if change == "pause" {
            try session.command(["set", "pause", "yes"])
            try await eventually("the stop", timeout: .seconds(1)) { session.property("core-idle")?.boolValue == true }
            let end = try #require(session.property("time-pos")?.doubleValue)
            #expect(abs(end - stop) < 0.005)
            try await Task.sleep(for: .milliseconds(400))
            #expect(session.property("time-pos")?.doubleValue == end)
            try session.command(["set", "pause", "no"])
        } else {
            try session.command(["seek", "8", "absolute+exact"])
        }
        let target = change == "seek" ? 8.2 : stop + 0.6
        try await eventually("playback goes on", timeout: .seconds(2)) {
            (session.property("time-pos")?.doubleValue ?? 0) > target
        }
        #expect(try #require(session.property("time-pos")?.doubleValue) < target + 0.5)
    }

    /// Without sound, a start can be given while the seek before it still loads.
    @Test(arguments: ["during a pause", "right after the press", "during a seek"])
    func `a start keeps the host time it is given`(when: String) async throws {
        let isSeeking = when.contains("seek")
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let session = try screen.session(options: isSeeking ? ["aid": "no"] : [:])
        defer { session.close() }
        if when.contains("press") {
            try await play(session, until: 1)
            try session.command(["set", "pause", "yes"])
        } else {
            try await play(session, until: 1, then: "pause")
        }

        if isSeeking {
            try session.command(["seek", "5", "absolute+exact"])
        }
        let position = try isSeeking ? 5 : #require(session.property("time-pos")?.doubleValue)
        let start = VideoRendererTap.now + 0.6
        try session.command(["set", "unpause-host-time", String(Int64(start * 1e9))])
        try session.command(["set", "pause", "no"])
        for after in [-0.1, 0.4] {
            try await Task.sleep(for: .seconds(start + after - VideoRendererTap.now))
            let expected = position + max(0, VideoRendererTap.now - start)
            #expect(try abs(#require(session.property("time-pos")?.doubleValue) - expected) < 0.1)
        }
    }

    /// The film's third track goes on at 12.037 s after a gap, and the first one has sound all along. An output that
    /// can't start at a host time starts once the picture gets to the sound.
    @Test(arguments: ["load", "seek"], [
        ("avfoundation", "3", 1.0),
        ("avfoundation", "3", 1.5),
        ("null", "3", 1),
        ("avfoundation", "1", 1),
    ])
    func `a prepared start keeps the frames in time when the sound begins later`(
        start: String,
        audio: (output: String, track: String, speed: Double)
    ) async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let tap = VideoRendererTap(screen.video)
        defer { tap.remove() }
        let session = try screen.session(options: sound.merging([
            "audio": audio.track,
            "ao": audio.output,
            "audio-prepare-paused": "yes",
            "speed": String(audio.speed),
            "start": start == "load" ? "11.8" : "13",
        ]) { $1 })
        defer { session.close() }
        try await session.load(TestPaths.testMedia("multitrack-uneven.mkv"))
        try await Task.sleep(for: .milliseconds(500))
        if start == "seek" {
            try session.command(["seek", "11.8", "absolute+exact"])
            try await Task.sleep(for: .milliseconds(500))
        }

        AudioStarts.record()
        defer { AudioStarts.end() }
        let before = tap.flushes.last ?? 0
        let ask = VideoRendererTap.now + 0.6
        try session.command(["set", "unpause-host-time", String(Int64(ask * 1e9))])
        try session.command(["set", "pause", "no"])
        try await eventually("frames") { frameGaps(tap, from: before).count > 14 }
        let gaps = frameGaps(tap, from: before)
        let tolerance = audio.output == "null" ? 0.02 : 0.003
        #expect(gaps.allSatisfy { abs($0 - 1 / 15 / audio.speed) < tolerance }, "\(gaps)")
        #expect(try abs(#require(session.property("total-avsync-change")?.doubleValue)) < tolerance)
        #expect(try abs(#require(session.property("avsync")?.doubleValue)) < 0.02)
        if audio.output == "avfoundation" {
            let late = try #require(AudioStarts.last) - ask
            #expect(abs(late - (audio.track == "3" ? 0.237 / audio.speed : 0)) < 0.005)
        }
    }

    @Test(arguments: [(1, 1.0), (2, 1), (1, 1.5)])
    func `a pause before late sound keeps the rest of its wait`(pauses: Int, speed: Double) async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let tap = VideoRendererTap(screen.video)
        defer { tap.remove() }
        let session = try screen.session(options: sound.merging([
            "audio": "3",
            "ao": "avfoundation",
            "audio-prepare-paused": "yes",
            "speed": String(speed),
            "start": "11.4",
        ]) { $1 })
        defer { session.close() }
        try await session.load(TestPaths.testMedia("multitrack-uneven.mkv"))
        try await Task.sleep(for: .milliseconds(500))
        let before = tap.flushes.last ?? 0
        for _ in 0 ..< pauses {
            try session.command(["set", "unpause-host-time", String(Int64((VideoRendererTap.now + 0.4) * 1e9))])
            try session.command(["set", "pause", "no"])
            try await Task.sleep(for: .milliseconds(600))
            try session.command(["set", "pause", "yes"])
            try await Task.sleep(for: .milliseconds(300))
        }
        let position = try #require(session.property("time-pos/full")?.doubleValue)
        #expect(position > 11.45 && position < 11.95)

        AudioStarts.record()
        defer { AudioStarts.end() }
        let ask = VideoRendererTap.now + 0.6
        try session.command(["set", "unpause-host-time", String(Int64(ask * 1e9))])
        try session.command(["set", "pause", "no"])
        try await eventually("the sound") { session.property("audio-pts")?.doubleValue ?? 0 > 12.2 }
        let late = try #require(AudioStarts.last) - ask
        #expect(abs(late - (12.037 - position) / speed) < 0.005, "\(late) s after the picture, from \(position) s")
        let gaps = frameGaps(tap, from: before)
        #expect(gaps.count > 8)
        #expect(gaps.allSatisfy { abs($0 - 1 / 15 / speed) < 0.003 }, "\(gaps)")
        #expect(try abs(#require(session.property("avsync")?.doubleValue)) < 0.02)
    }

    /// Frames are queued half a second ahead, and the new sound must not take that for the position.
    @Test
    func `an audio change keeps the position with the clock`() async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let session = try screen.session(options: ["aid": "1", "avfoundation-queue-lead-ms": "500"])
        defer { session.close() }
        try await session.load(TestPaths.multitrackMedia)
        try session.command(["set", "pause", "no"])
        try await eventually("playback") { (session.property("time-pos")?.doubleValue ?? 0) > 1.5 }

        try session.command(["set", "aid", "2"])
        let picture = try await session.watchPicture(for: 2)
        #expect(picture.longestStand < 0.2)
        #expect(abs(picture.drift) < 0.1)
        #expect(session.property("audio-codec-name")?.stringValue == "opus")
        #expect(try abs(#require(session.property("audio-pts")?.doubleValue) - picture.position) < 0.1)
    }

    /// Frames wait for the resume, and the new sound starts where the clock stands, not after the last of them.
    @Test(arguments: ["host", "media"], ["pause", "playback-hold"])
    func `an audio change while playback stands still keeps the position`(presentation: String, stop: String) async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let tap = VideoRendererTap(screen.video)
        defer { tap.remove() }
        let session = try screen.session(options: sound.merging([
            "audio": "1",
            "avfoundation-presentation": presentation,
        ]) { $1 })
        defer { session.close() }
        try await play(session, until: 1.5, then: stop)

        let position = session.property("time-pos")?.doubleValue
        try session.command(["set", "aid", "2"])
        try await eventually("the new track") { session.property("audio-codec-name")?.stringValue == "opus" }
        try await Task.sleep(for: .milliseconds(300))
        #expect(session.property("time-pos")?.doubleValue == position)

        AudioStarts.record()
        defer { AudioStarts.end() }
        let stopped = tap.clock
        try session.command(["set", stop, "no"])
        let picture = try await session.watchPicture(for: 2)
        let start = VideoRendererTap.now - (tap.clock - stopped)
        #expect(try abs(#require(AudioStarts.last) - start) < 0.01, "The new sound starts with the picture")
        #expect(picture.longestStand < 0.2)
        #expect(abs(picture.drift) < 0.1)
        #expect(try abs(#require(session.property("audio-pts")?.doubleValue) - picture.position) < 0.1)
    }

    /// A step isn't playback, so its frame doesn't wait for the display's lead.
    @Test
    func `a frame step shows its frame at once`() async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let session = try screen.session(options: [:])
        defer { session.close() }
        try await play(session, until: 1, then: "pause")

        // A step ends with a pause on its frame.
        for _ in 0 ..< 4 {
            let asked = VideoRendererTap.now
            try session.command(["frame-step"])
            try await eventually("the step", pollInterval: .milliseconds(2)) {
                session.property("pause")?.boolValue == true
            }
            #expect(VideoRendererTap.now - asked < 0.15)
        }
    }

    /// With frames waiting, a step plays until the renderer takes one more. The first can end at
    /// once, when the pause came just before that.
    @Test(arguments: ["host", "media"])
    func `frame steps after a pause go on one frame at a time`(presentation: String) async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let session = try screen.session(options: ["avfoundation-presentation": presentation])
        defer { session.close() }
        try await play(session, film(), until: 1, then: "pause")

        var positions: [Double] = []
        for _ in 0 ..< 6 {
            try session.command(["frame-step"])
            try await eventually("the step", pollInterval: .milliseconds(2)) {
                session.property("pause")?.boolValue == true
            }
            try await Task.sleep(for: .milliseconds(100))
            try positions.append(#require(session.property("time-pos")?.doubleValue))
        }
        let steps = zip(positions, positions.dropFirst()).map { $1 - $0 }
        // The renderer's moment moves by up to half a frame, and the next step makes up for it.
        #expect(steps.allSatisfy { (0.01 ..< 0.06).contains($0) }, "\(steps)")
        #expect((0.17 ..< 0.25).contains(positions[5] - positions[0]), "\(steps)")
    }

    /// The clock mostly stops inside a frame, so the step starts from the frame, not from the clock.
    @Test(arguments: ["host", "media"], [-1.0, 1])
    func `a step by seeking after a pause shows the frame next to it`(
        presentation: String,
        step: Double
    ) async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let session = try screen.session(options: ["avfoundation-presentation": presentation])
        defer { session.close() }

        // One of these pauses at the start of a frame would hide the fault, all three wouldn't.
        for until in [1.0, 2.0, 3.0] {
            try await play(session, film(), until: until, then: "pause")
            let paused = try #require(session.property("time-pos")?.doubleValue)
            // The file rounds the frames' times to milliseconds.
            let shown = (((paused * 1000 + 0.01).rounded(.down) + 0.5) * 0.024).rounded(.down)
            for count in [1.0, 2.0] {
                try session.command(step < 0 ? ["frame-back-step"] : ["frame-step", "1", "seek"])
                try await eventually("step \(count) from \(paused)") {
                    // A step during another one's seek is ignored, and the position is the seek's target by then.
                    session.property("seeking")?.boolValue == false
                        && abs((session.property("time-pos")?.doubleValue ?? 0) - (shown + count * step) / 24) < 0.002
                }
            }
        }
    }

    /// How far apart the renderer's frames are, from the given one on. A frame can come again, with its subtitles.
    private func frameGaps(_ tap: VideoRendererTap, from first: Int) -> [Double] {
        let times: [Double] = tap.frames.dropFirst(first).reduce(into: []) { times, frame in
            if frame.time - (times.last ?? 0) > 0.001 {
                times.append(frame.time)
            }
        }
        return zip(times, times.dropFirst()).map { $1 - $0 }
    }

    private func film() throws -> URL {
        try TestPaths.testMedia("audio-dts-multitrack.mkv")
    }

    private func play(
        _ session: NativePlaybackSession,
        _ media: URL = TestPaths.multitrackMedia,
        until position: Double,
        then stop: String? = nil
    ) async throws {
        try await session.load(media)
        try session.command(["set", "pause", "no"])
        try await eventually("playback") { (session.property("time-pos")?.doubleValue ?? 0) > position }
        guard let stop else { return }

        try session.command(["set", stop, "yes"])
        try await eventually("the stop") { session.property("core-idle")?.boolValue == true }
        try await Task.sleep(for: .milliseconds(200))
    }
}
#endif

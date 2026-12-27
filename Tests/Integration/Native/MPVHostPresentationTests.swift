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

    /// A user's pause plays the queued frames first. A hold stops at once, with frames queued for the resume.
    @Test(
        .enabled(if: HostPresentationScreen.isOn, "Reads what the screen shows, so it needs one that is on and unlocked."),
        arguments: ["pause", "playback-hold"]
    )
    func `a subtitle change while playback stands still shows at once`(stop: String) async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let session = try screen.session(options: ["sid": "2", "sub-visibility": "no", "start": "1.5"])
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
    @Test(arguments: [1.0, 4])
    func `a subtitle changed during a hold keeps its time`(edge: Double) async throws {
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
        try await play(session, until: edge - 0.25, then: "playback-hold")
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
        try session.command(["set", "playback-hold", "no"])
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

    /// The display takes a frame well before it shows it, so one that comes later never shows.
    @Test(arguments: ["host", "media"], ["pause", "playback-hold"])
    func `the first frame of a resume is due a queue lead after it`(presentation: String, stop: String) async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let tap = VideoRendererTap(screen.video)
        defer { tap.remove() }
        let session = try screen.session(options: ["avfoundation-presentation": presentation])
        defer { session.close() }
        try await play(session, until: 1, then: stop)

        let before = tap.frames.count
        let stopped = tap.clock
        let asked = VideoRendererTap.now
        try session.command(["set", stop, "no"])
        try await eventually("frames") { tap.frames.count >= before + 8 }

        // A hold leaves frames in the renderer.
        let first = try #require(tap.frames.enumerated().first { $0.offset >= before || $0.element.time > stopped })
        let due = if first.offset < before {
            VideoRendererTap.now + first.element.time - tap.clock - asked
        } else {
            try #require(first.element.due) - asked
        }
        #expect((0.23 ..< 0.27).contains(due), "\(due)")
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
        #expect(frames.allSatisfy { ($0.notice ?? 0) > 0.2 }, "\(frames.map(\.notice))")
        #expect(zip(frames, frames.dropFirst()).allSatisfy { $1.time - $0.time < 0.01 }, "\(frames.map(\.time))")
    }

    @Test(arguments: ["load", "seek", "next file"])
    func `a restart shows its first frame at once and the next one a queue lead later`(start: String) async throws {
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
        let before = tap.frames.count
        if start == "seek" {
            try session.command(["seek", "5", "absolute+exact"])
        } else {
            try await session.load(media)
        }

        // Frames from before a seek may still come first.
        var frames: [VideoRendererTap.Frame] = []
        try await eventually("frames") {
            let new = tap.frames.dropFirst(before)
            guard let shown = new.lastIndex(where: { ($0.notice ?? 0) < 0.05 }) else { return false }

            frames = Array(new[shown...])
            return frames.count > 8
        }
        // The first frame may come again, with its subtitles.
        let next = try #require(frames.first { $0.time - frames[0].time > 0.05 }?.due)
        let wait = next - frames[0].enqueued
        #expect((0.24 ..< 0.3).contains(wait), "\(frames)")
        // A subtitle that changes meanwhile doesn't bring a later frame forward.
        #expect(zip(frames, frames.dropFirst()).allSatisfy { $0.time < $1.time }, "\(frames)")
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
            #expect(end < stop + 0.5)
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
    @Test(arguments: [false, true])
    func `a start keeps the host time it is given`(isSeeking: Bool) async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let session = try screen.session(options: isSeeking ? ["aid": "no"] : [:])
        defer { session.close() }
        try await play(session, until: 1, then: "pause")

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

    private func play(
        _ session: NativePlaybackSession,
        _ media: URL = TestPaths.multitrackMedia,
        until position: Double,
        then stop: String
    ) async throws {
        try await session.load(media)
        try session.command(["set", "pause", "no"])
        try await eventually("playback") { (session.property("time-pos")?.doubleValue ?? 0) > position }
        try session.command(["set", stop, "yes"])
        try await eventually("the stop") { session.property("core-idle")?.boolValue == true }
        try await Task.sleep(for: .milliseconds(200))
    }
}
#endif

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
        arguments: ["host", "media"]
    )
    func `a subtitle change while paused shows at once`(presentation: String) async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let session = try screen.session(options: [
            "avfoundation-presentation": presentation,
            "sid": "2",
            "sub-visibility": "no",
            "start": "1.5",
        ])
        defer { session.close() }
        try await play(session, until: 1.8, then: "pause")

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
        try session.command(["set", "pause", "no"])
        for _ in 0 ..< 20 {
            try await Task.sleep(for: .milliseconds(10))
            #expect(screen.subtitlePixels > 0)
        }
        try await eventually("the picture moves on") { screen.picture != picture }
    }

    /// The cue lasts from 1 s to 4 s, and the frames queued for the resume reach past its start or its end. The output
    /// tells the subtitle layer when to change, which it can do with the screen locked too.
    @Test(arguments: [1.0, 4])
    func `a subtitle changed while paused keeps its time`(edge: Double) async throws {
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
        try await play(session, until: edge - 0.25, then: "pause")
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
        try session.command(["set", "pause", "no"])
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
            // While the display sleeps, the layer takes no more than these.
            #expect(tap.frames.count { $0.time > tap.clock } >= 2)
            offsets.append(position - tap.clock)
            try session.command(["set", "pause", "no"])
        }
        #expect(offsets.allSatisfy { abs($0 - offsets[0]) < 0.004 }, "\(offsets)")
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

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
    @Test(arguments: ["pause", "playback-hold"])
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

    /// The cue lasts from 1 s to 4 s, and the frames queued for the resume reach past its start or its end.
    @Test(arguments: [1.0, 4])
    func `a subtitle changed during a hold keeps its time`(edge: Double) async throws {
        let isStart = edge == 1
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let session = try screen.session(options: [
            "sid": "2",
            "sub-visibility": isStart ? "no" : "yes",
            "start": "\(edge - 0.6)",
            "avfoundation-queue-lead-ms": "500",
        ])
        defer { session.close() }
        try await play(session, until: edge - 0.25, then: "playback-hold")
        try #require(#require(session.property("time-pos")?.doubleValue) < edge)

        if !isStart {
            #expect(screen.subtitlePixels > 0)
            try session.command(["set", "sub-visibility", "no"])
            try await eventually("the subtitle goes", timeout: .seconds(1)) { screen.subtitlePixels <= 0 }
        }
        try session.command(["set", "sub-visibility", "yes"])
        try await Task.sleep(for: .milliseconds(300))
        #expect((screen.subtitlePixels > 0) == !isStart)

        try session.command(["set", "playback-hold", "no"])
        while (screen.subtitlePixels > 0) != isStart {
            try await Task.sleep(for: .milliseconds(5))
            try #require(#require(session.property("time-pos")?.doubleValue) < edge + 0.1)
        }
        #expect(try #require(session.property("time-pos")?.doubleValue) > edge - 0.1)
    }

    /// The only subtitle track, so no other keeps the reading going. Its cues start at 2.5 s and 4 s, the second not
    /// read yet.
    @Test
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
    @Test(arguments: ["while paused", "while paused, in the middle of a read", "after a short resume"])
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

    private func play(_ session: NativePlaybackSession, until position: Double, then stop: String) async throws {
        try await session.load(TestPaths.multitrackMedia)
        try session.command(["set", "pause", "no"])
        try await eventually("playback") { (session.property("time-pos")?.doubleValue ?? 0) > position }
        try session.command(["set", stop, "yes"])
        try await eventually("the stop") { session.property("core-idle")?.boolValue == true }
        try await Task.sleep(for: .milliseconds(200))
    }
}
#endif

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
}
#endif

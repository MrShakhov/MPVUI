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
        let session = try screen.session(options: ["sid": "1", "sub-visibility": "no"])
        defer { session.close() }
        try await session.load(TestPaths.multitrackMedia)
        try session.command(["set", "pause", "no"])
        try await eventually("playback") { (session.property("time-pos")?.doubleValue ?? 0) > 0.8 }

        try session.command(["set", stop, "yes"])
        try await eventually("the stop") { session.property("core-idle")?.boolValue == true }
        try await Task.sleep(for: .milliseconds(200))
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

    /// Its packets have to be read again, which takes a while over a network.
    @Test
    func `an embedded subtitle selected while paused shows once it arrives`() async throws {
        let stream = try SyntheticCacheStream(contents: Data(contentsOf: TestPaths.multitrackMedia))
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let session = try screen.session(options: ["sid": "no", "start": "1"])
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
        try session.command(["set", "sid", "1"])
        try await eventually("the packets are read again") { stream.isWaiting }
        try await Task.sleep(for: .milliseconds(200))
        #expect(screen.subtitlePixels <= 0)

        stream.release()
        try await eventually("the subtitle shows", timeout: .seconds(2)) { screen.subtitlePixels > 0 }
    }
}
#endif

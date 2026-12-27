import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing

/// An audio track selected during playback starts where the picture is by then.
@Suite(.tags(.integration, .nativePatch), .serialized)
@MainActor
struct MPVAudioTrackJoinTests {

    enum LateChange: CaseIterable {

        case playing
        case twice
        case afterSeek
        case nearTheEnd
    }

    /// The source takes 1.5 s before it delivers the new track.
    @Test(arguments: LateChange.allCases)
    func `the picture plays on until a late audio track joins it`(change: LateChange) async throws {
        let stream = try SeekGatedMediaStream(TestPaths.multitrackMedia)
        let session = try await gatedSession(stream, start: change == .nearTheEnd ? 16 : 1)
        defer {
            stream.resume()
            withExtendedLifetime(stream) { session.close() }
        }
        if change == .afterSeek {
            try session.command(["seek", "9", "absolute+exact"])
            try await eventually("the seek completes") { session.property("time-pos")?.doubleValue ?? 0 > 9.1 }
        }

        stream.arm()
        try session.command(["set", "aid", "2"])
        if change == .twice {
            try session.command(["set", "aid", "1"])
        }
        let picture = try await session.watchPicture(for: 3.5) { elapsed in
            if elapsed > 1.5 {
                stream.resume()
            }
        }
        #expect(picture.longestStand < 0.25)
        #expect(abs(picture.drift) < 0.15)
        #expect(session.property("audio-codec-name")?.stringValue == (change == .twice ? "aac" : "opus"))
        #expect(try abs(#require(session.property("audio-pts")?.doubleValue) - picture.position) < 0.2)
    }

    /// The source delivers twice what the film takes, so that the new track catches up slowly. An uneven one, which
    /// starts to be so with the film cached, rests longer than a track that has only just caught up can bridge.
    @Test(arguments: [false, true])
    func `a new audio track from a slow source starts once it can go on`(isUneven: Bool) async throws {
        let stream = try SyntheticCacheStream(
            contents: Data(contentsOf: TestPaths.multitrackMedia),
            deliveryBytesPerSecond: isUneven ? nil : 42000
        )
        let session = try NativePlaybackSession(options: [
            "audio": "1",
            "sid": "no",
            "sub-auto": "no",
            "cache": "yes",
            "cache-secs": "60",
        ])
        defer { withExtendedLifetime(stream) { session.close() } }
        try session.registerStream(
            protocol: "slow",
            userData: Unmanaged.passUnretained(stream).toOpaque(),
            open: SyntheticCacheStream.open
        )
        try await session.load(argument: "slow://multitrack.mkv", named: "the slow file")
        try session.command(["set", "pause", "no"])
        try await eventually("playback", timeout: .seconds(10)) { session.property("time-pos")?.doubleValue ?? 0 > 3 }

        if isUneven {
            stream.deliverUnevenly(bytesPerSecond: 42000)
        }
        try session.command(["set", "aid", "2"])
        let picture = try await session.watchPicture(for: 7)
        #expect(picture.longestStand < 0.25)
        #expect(abs(picture.drift) < 0.15)
        #expect(try abs(#require(session.property("audio-pts")?.doubleValue) - picture.position) < 0.2)
    }

    /// Like a broadcast: about 1.5 s are ever ahead of the picture, less than `cache-pause-wait`. With time shift, what
    /// was read can be read again. The last subtitle is from 3 s and the next one comes at 19 s.
    @Test(arguments: [false, true])
    func `a new audio track starts in a live stream`(isSeekable: Bool) async throws {
        let stream = try SyntheticCacheStream(contents: Data(contentsOf: TestPaths.multitrackMedia), isSeekable: isSeekable)
        let bytesPerSecond = 21000.0
        stream.hold(at: Int64(bytesPerSecond * 1.5))
        let session = try NativePlaybackSession(options: [
            "audio": "1",
            "sid": "1",
            "sub-auto": "no",
            "cache": "yes",
            "cache-pause": "no",
            "cache-pause-wait": "3",
            // The first subtitle lasts until 18 s. Going back for it would read the last one again too.
            "demuxer-mkv-subtitle-preroll-secs-index": "0",
            // The index is at the end of the file.
            "index": "recreate",
        ])
        defer {
            stream.release()
            withExtendedLifetime(stream) { session.close() }
        }
        try session.registerStream(
            protocol: "live",
            userData: Unmanaged.passUnretained(stream).toOpaque(),
            open: SyntheticCacheStream.open
        )
        try await session.load(argument: "live://multitrack.mkv", named: "the live stream")
        try session.command(["set", "pause", "no"])
        let clock = ContinuousClock()
        let start = clock.now
        func deliver() {
            stream.hold(at: Int64(bytesPerSecond * ((clock.now - start) / .seconds(1) + 1.5)))
        }
        try await eventually("playback", timeout: .seconds(15)) {
            deliver()
            return session.property("time-pos")?.doubleValue ?? 0 > 11
        }
        #expect(session.property("demuxer-cache-duration")?.doubleValue ?? 10 < 3)

        try session.command(["set", "aid", "2"])
        try await eventually("the new track plays with the picture") {
            deliver()
            return session.property("audio-codec-name")?.stringValue == "opus"
                && abs((session.property("audio-pts")?.doubleValue ?? 0) - (session.property("time-pos")?.doubleValue ?? 10)) < 0.2
        }
        let startedAt = try #require(session.property("time-pos")?.doubleValue)
        #expect(startedAt < 14, "It waited for something else")
    }

    /// Track 2 ends at 6 s, track 3 has nothing from there to 12 s.
    @Test(arguments: [2, 3])
    func `the picture plays on when a late audio track has nothing to play`(track: Int) async throws {
        let stream = try SeekGatedMediaStream(TestPaths.testMedia("multitrack-uneven.mkv"))
        let session = try await gatedSession(stream, start: 8)
        defer {
            stream.resume()
            withExtendedLifetime(stream) { session.close() }
        }
        stream.arm()
        try session.command(["set", "aid", "\(track)"])
        let picture = try await session.watchPicture(for: 6) { elapsed in
            if elapsed > 1.5 {
                stream.resume()
            }
        }
        #expect(picture.longestStand < 0.25)
        #expect(abs(picture.drift) < 0.15)
        if track == 3 {
            #expect(try abs(#require(session.property("audio-pts")?.doubleValue) - picture.position) < 0.2)
        }
    }

    /// Playing track 1, with everything up to the end of the file read.
    private func gatedSession(_ stream: SeekGatedMediaStream, start: Double) async throws -> NativePlaybackSession {
        let session = try NativePlaybackSession(options: [
            "audio": "1",
            "sid": "no",
            "sub-auto": "no",
            "cache": "yes",
            "cache-secs": "60",
            "start": "\(start)",
        ])
        try session.registerStream(
            protocol: "gated",
            userData: Unmanaged.passUnretained(stream).toOpaque(),
            open: SeekGatedMediaStream.open
        )
        try await session.load(argument: "gated://media.mkv", named: "the gated file")
        try await eventually("the file is cached up to its end") {
            session.property("demuxer-cache-state")?.mapValue?["idle"]?.boolValue == true
        }
        try session.command(["set", "pause", "no"])
        try await eventually("playback") { session.property("audio-pts")?.doubleValue != nil }
        return session
    }
}

import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.integration), .serialized)
@MainActor
struct MPVAudioTrackSwitchingTests {

    enum CachedChange: CaseIterable {

        case playing
        case paused
        case twice
        case afterSeek
        case nearTheEnd
    }

    /// The output queues seconds of audio, which a route change or a failure takes with it.
    @Test
    func `a reloaded output goes on from what was heard`() async throws {
        // Gapless audio reports the end of the file once it is queued.
        let session = try NativePlaybackSession(options: [
            "ao-null-buffer": "0.2",
            "audio": "auto",
            "audio-buffer": "2",
            "gapless-audio": "no",
        ])
        defer { session.close() }
        try session.command(["loadfile", TestPaths.testMedia("audio-pcm-stereo.mka").path])
        try session.command(["set", "pause", "no"])
        // The second time, all of the 6 s file is queued.
        for position in [1.5, 4.5] {
            try await eventually("audio plays to \(position) s") { (session.property("audio-pts")?.doubleValue ?? 0) > position }
            let heard = try #require(session.property("audio-pts")?.doubleValue)
            try session.command(["ao-reload"])
            try await eventually("audio plays again") {
                guard let current = session.property("audio-pts")?.doubleValue else { return false }

                return current > heard + 0.1
            }
            #expect(try #require(session.property("audio-pts")?.doubleValue) < heard + 0.8)
        }
    }

    @Test(arguments: [1, 2])
    func `audio refresh retains buffered video while replacing the audio stream`(initialTrack: Int) async throws {
        let stream = try SeekGatedMediaStream(TestPaths.multitrackMedia)

        let session = try NativePlaybackSession(options: [
            "audio": "\(initialTrack)",
            "sid": "1",
            "sub-auto": "no",
            "sub-text-intercept": "yes",
            "cache": "yes",
            "cache-secs": "10",
            "cache-pause": "yes",
            "start": "1",
        ])

        defer {
            stream.resume()
            withExtendedLifetime(stream) { session.close() }
        }

        try session.registerStream(
            protocol: "gated",
            userData: Unmanaged.passUnretained(stream).toOpaque(),
            open: SeekGatedMediaStream.open
        )

        try session.command(["loadfile", "gated://multitrack.mkv"])
        try await eventually("initial frame settles before measuring the packet cache") { session.consumePlaybackRestart() }

        try await eventually("audio and video are buffered before switching") {
            session.property("demuxer-cache-duration")?.doubleValue ?? 0 > 8
                && session.property("time-pos")?.doubleValue != nil
                && session.property("demuxer-cache-state")?.mapValue?["idle"]?.boolValue == true
        }

        let bufferedVideo = try #require(videoCacheDuration(session))
        let position = try #require(session.property("time-pos")?.doubleValue)
        let destination = 3 - initialTrack

        stream.arm()
        try session.command(["set", "aid", "\(destination)"])
        try await eventually("audio refresh reaches the delayed source") { stream.isBlocked }

        #expect(videoCacheDuration(session) == bufferedVideo)
        #expect(session.property("aid")?.integerValue == Int64(destination))
        #expect(session.property("pause")?.boolValue == true)
        #expect(session.property("time-pos")?.doubleValue == position)

        stream.resume()
        try session.command(["set", "pause", "no"])

        try await eventually("new audio codec plays in sync with retained video") {
            session.property("audio-codec-name")?.stringValue == (destination == 1 ? "aac" : "opus")
                && session.property("audio-pts")?.doubleValue ?? 0 > position + 1
                && session.property("time-pos")?.doubleValue ?? 0 > position + 1
                && abs(session.property("avsync")?.doubleValue ?? 10) < 0.15
        }

        #expect(MPVTextSubtitleParser.snapshot(from: session.property("sub-text-snapshot")).text.contains("long cue"))

        // Switching back must decode the current position, not stale packets
        // left over from the track's previous selection.
        try session.command(["set", "aid", "\(initialTrack)"])

        try await eventually("returning to the previous track stays synchronized") {
            session.property("audio-codec-name")?.stringValue == (initialTrack == 1 ? "aac" : "opus")
                && session.property("audio-pts")?.doubleValue ?? 0 > position + 1
                && abs(session.property("avsync")?.doubleValue ?? 10) < 0.15
        }

        try session.command(["set", "pause", "yes"])
        try session.command(["seek", "7", "absolute+exact"])

        try await eventually("explicit seek still repositions video and subtitles") {
            abs((session.property("time-pos")?.doubleValue ?? 0) - 7) < 0.15
                && MPVTextSubtitleParser.snapshot(from: session.property("sub-text-snapshot")).text == "long cue"
        }
    }

    /// Any seek in the file would wait at the gate for good.
    @Test(arguments: CachedChange.allCases)
    func `a cached audio track plays without reading the file again`(change: CachedChange) async throws {
        let stream = try SeekGatedMediaStream(TestPaths.multitrackMedia)
        let session = try await cachingSession(stream, options: ["start": change == .nearTheEnd ? "17" : "1"])
        defer {
            stream.resume()
            withExtendedLifetime(stream) { session.close() }
        }
        stream.arm()
        if change != .paused {
            try session.command(["set", "pause", "no"])
            try await eventually("playback") { session.property("audio-pts")?.doubleValue != nil }
        }
        if change == .afterSeek {
            try session.command(["seek", "9", "absolute+exact"])
        }
        try session.command(["set", "aid", "2"])
        if change == .twice {
            try await eventually("the second track plays") { session.property("audio-codec-name")?.stringValue == "opus" }
            try session.command(["set", "aid", "1"])
        }
        try session.command(["set", "pause", "no"])

        let codec = change == .twice ? "aac" : "opus"
        let position = switch change {
        case .afterSeek: 9.0
        case .nearTheEnd: 17.0
        default: 1.0
        }
        try await eventually("the new track plays with the picture") {
            session.property("audio-codec-name")?.stringValue == codec
                && session.property("audio-pts")?.doubleValue ?? 0 > position + 1.5
                && session.property("time-pos")?.doubleValue ?? 0 > position + 1.5
                && abs(session.property("avsync")?.doubleValue ?? 10) < 0.15
        }
        #expect(stream.isArmed)
        if change == .nearTheEnd {
            try await eventually("the file ends") { session.property("eof-reached")?.boolValue == true }
            #expect(session.property("time-pos")?.doubleValue ?? 0 > 20)
        }
    }

    /// The part from 10 s on was cached first. The one from 5 s on has reached it since.
    @Test
    func `an audio track stays cached when two parts of the cache are joined`() async throws {
        let stream = try SeekGatedMediaStream(TestPaths.multitrackMedia)
        let session = try await cachingSession(stream, options: ["start": "10"])
        defer {
            stream.resume()
            withExtendedLifetime(stream) { session.close() }
        }
        try await joinCachedParts(session, from: 5)
        stream.arm()
        try session.command(["set", "aid", "2"])
        try session.command(["set", "speed", "4"])
        try session.command(["set", "pause", "no"])
        // The parts meet at about 11 s.
        for position in [6.0, 14] {
            try await eventually("the new track plays with the picture at \(position) s") {
                session.property("audio-codec-name")?.stringValue == "opus"
                    && session.property("audio-pts")?.doubleValue ?? 0 > position
                    && session.property("time-pos")?.doubleValue ?? 0 > position
                    && abs(session.property("avsync")?.doubleValue ?? 10) < 0.15
            }
        }
        #expect(stream.isArmed, "The file is read again")
    }

    /// The later part has track 2 only from about 14 s on, and the earlier one ends at about 11 s. Only the picture plays: a
    /// change back to track 1 would shorten the later part.
    @Test
    func `joined parts of the cache leave no gap in an audio track`() async throws {
        let stream = try SeekGatedMediaStream(TestPaths.multitrackMedia)
        let session = try await cachingSession(stream, options: [
            "audio": "no",
            "demuxer-cache-other-tracks": "no",
            "start": "10",
        ])
        defer {
            stream.resume()
            withExtendedLifetime(stream) { session.close() }
        }
        try session.command(["seek", "15", "absolute+exact"])
        try await eventually("the seek completes") {
            session.property("seeking")?.boolValue == false && session.property("time-pos")?.doubleValue ?? 0 > 14.9
        }
        try session.command(["set", "demuxer-cache-other-tracks", "yes"])
        stream.arm()
        try session.command(["set", "aid", "2"])
        try await eventually("track 2 is read") { stream.isBlocked }
        stream.resume()
        try await eventually("the file is cached up to its end again") {
            session.property("demuxer-cache-state")?.mapValue?["idle"]?.boolValue == true
        }
        try session.command(["set", "aid", "no"])
        try await joinCachedParts(session, from: 5)

        stream.arm()
        try session.command(["set", "aid", "2"])
        try await eventually("the file is read again") { stream.isBlocked }
    }

    /// The picture wasn't read, so the file is read again. Packets that are cached already must not be queued twice,
    /// whether the track was selected at that time (1) or only cached (2).
    @Test(arguments: ["1", "2"])
    func `audio changes while the file is read again leave no packets twice`(played: String) async throws {
        let stream = try SeekGatedMediaStream(TestPaths.multitrackMedia)
        let session = try await cachingSession(stream, options: ["gapless-audio": "no", "start": "17"])
        defer {
            stream.resume()
            withExtendedLifetime(stream) { session.close() }
        }
        try session.command(["set", "vid", "no"])
        stream.arm()
        try session.command(["set", "vid", "1"])
        try await eventually("the file is read again") { stream.isBlocked }
        for track in ["2", "1", "2"] {
            try session.command(["set", "aid", track])
        }
        stream.resume()
        try await eventually("the file is cached up to its end again") {
            session.property("demuxer-cache-state")?.mapValue?["idle"]?.boolValue == true
        }

        try session.command(["set", "aid", played])
        try session.command(["set", "pause", "no"])
        try await eventually("the file ends without playing the last seconds twice", timeout: .seconds(6)) {
            session.property("eof-reached")?.boolValue == true
        }
    }

    /// Track 2 has come to about 2 s when the picture is read again from 14 s on. What it misses in between must not count as
    /// cached.
    @Test
    func `a change before the last one caught up leaves no gap in the cache`() async throws {
        let stream = try SyntheticCacheStream(contents: Data(contentsOf: TestPaths.multitrackMedia))
        let session = try NativePlaybackSession(options: [
            "audio": "1",
            "sid": "no",
            "sub-auto": "no",
            "cache": "yes",
            "cache-pause": "no",
            "cache-secs": "60",
            // Nothing is kept until the first change.
            "demuxer-cache-other-tracks": "no",
            "pause": "yes",
        ])
        defer {
            stream.release()
            withExtendedLifetime(stream) { session.close() }
        }
        try session.registerStream(
            protocol: "held",
            userData: Unmanaged.passUnretained(stream).toOpaque(),
            open: SyntheticCacheStream.open
        )
        func isCachedToTheEnd() -> Bool {
            session.property("demuxer-cache-state")?.mapValue?["idle"]?.boolValue == true
        }
        try await session.load(argument: "held://media.mkv", named: "the held file")
        try await eventually("the file is cached up to its end") { isCachedToTheEnd() }
        try session.command(["set", "demuxer-cache-other-tracks", "yes"])

        stream.hold(at: 40000)
        try session.command(["set", "aid", "2"])
        try await eventually("track 2 is read up to the held offset") { stream.isWaiting }
        try session.command(["set", "aid", "1"])
        try session.command(["seek", "15", "absolute+exact"])
        try await eventually("the picture is far past it") { session.property("time-pos")?.doubleValue ?? 0 > 14.9 }
        try session.command(["set", "vid", "no"])
        try session.command(["set", "vid", "1"])
        stream.release()
        try await eventually("the file is cached up to its end again") { isCachedToTheEnd() }

        try session.command(["set", "aid", "2"])
        let ranges = try #require(session.property("demuxer-cache-state")?.mapValue?["seekable-ranges"]?.arrayValue)
        let start = try #require(ranges.last?.mapValue?["start"]?.doubleValue)
        #expect(start > 3)
    }

    /// The other track takes about 60 kB from here to the end.
    @Test
    func `an audio track too large for the cache is read again`() async throws {
        let stream = try SeekGatedMediaStream(TestPaths.multitrackMedia)
        let session = try await cachingSession(stream, options: [
            "demuxer-donate-buffer": "no",
            "demuxer-max-back-bytes": "65536",
        ])
        defer {
            stream.resume()
            withExtendedLifetime(stream) { session.close() }
        }
        stream.arm()
        try session.command(["set", "aid", "2"])
        try await eventually("the file is read again") { stream.isBlocked }
        stream.resume()
        try session.command(["set", "pause", "no"])
        try await eventually("the new track plays with the picture") {
            session.property("audio-codec-name")?.stringValue == "opus"
                && session.property("audio-pts")?.doubleValue ?? 0 > 2
                && abs(session.property("avsync")?.doubleValue ?? 10) < 0.15
        }
    }

    /// Without a limit of their own, the three audio tracks would leave the picture about 3 s.
    @Test
    func `cached audio tracks leave half of the seek history to the picture`() async throws {
        let stream = try SeekGatedMediaStream(TestPaths.testMedia("multitrack-uneven.mkv"))
        let session = try await cachingSession(stream, options: historyOptions(bytes: 300_000))
        defer { withExtendedLifetime(stream) { session.close() } }
        try await play(session, to: 18)

        let ranges = try #require(session.property("demuxer-cache-state")?.mapValue?["seekable-ranges"]?.arrayValue)
        let start = try #require(ranges.last?.mapValue?["start"]?.doubleValue)
        #expect(start < 12.5)
    }

    /// A seek back makes most of the cache something still to be played. Nothing is added to it.
    @Test
    func `a seek back in the cache keeps the other audio tracks`() async throws {
        let stream = try SeekGatedMediaStream(TestPaths.testMedia("multitrack-uneven.mkv"))
        let session = try await cachingSession(stream, options: historyOptions(bytes: 1_300_000))
        defer {
            stream.resume()
            withExtendedLifetime(stream) { session.close() }
        }
        try await play(session, to: 16)
        stream.arm()
        try session.command(["seek", "1", "absolute+exact"])
        try await eventually("the seek completes") { session.property("time-pos")?.doubleValue ?? 20 < 3 }
        try session.command(["set", "aid", "1"])
        try await eventually("the track plays with the picture, or the file is read again") {
            stream.isBlocked
                || abs((session.property("audio-pts")?.doubleValue ?? 0) - (session.property("time-pos")?.doubleValue ?? 10)) < 0.2
        }
        #expect(!stream.isBlocked, "The file is read again")
    }

    /// Track 2 ends at 6 s. What the others have played since then is history all the same.
    @Test
    func `a selected track that has ended keeps the others cached`() async throws {
        let stream = try SeekGatedMediaStream(TestPaths.testMedia("multitrack-uneven.mkv"))
        let session = try await cachingSession(stream, options: historyOptions(bytes: 450_000).merging([
            "audio": "2",
            "demuxer-max-bytes": "60000",
        ]) { $1 })
        defer {
            stream.resume()
            withExtendedLifetime(stream) { session.close() }
        }
        try await play(session, to: 12)
        stream.arm()
        try session.command(["set", "aid", "1"])
        // Without a track to follow, `audio-pts` is the picture's.
        let changedAt = try #require(session.property("time-pos")?.doubleValue)
        try await eventually("the track plays with the picture, or the file is read again") {
            stream.isBlocked
                || session.property("time-pos")?.doubleValue ?? 0 > changedAt + 0.5
                && abs((session.property("audio-pts")?.doubleValue ?? 0) - (session.property("time-pos")?.doubleValue ?? 10)) < 0.2
        }
        #expect(!stream.isBlocked, "The file is read again")
    }

    /// Track 2 ends at 6 s, track 3 has nothing from there to 12 s.
    @Test(arguments: [2, 3], [5.0, 7])
    func `a cached track that ends or has a gap doesn't hold up the picture`(track: Int, start: Double) async throws {
        let stream = try SeekGatedMediaStream(TestPaths.testMedia("multitrack-uneven.mkv"))
        let session = try await cachingSession(stream, options: ["start": "\(start)"])
        defer {
            stream.resume()
            withExtendedLifetime(stream) { session.close() }
        }
        stream.arm()
        try session.command(["set", "pause", "no"])
        try session.command(["set", "aid", "\(track)"])

        let clock = ContinuousClock()
        try await eventually("playback") { session.property("time-pos")?.doubleValue ?? 0 > start + 0.2 }
        let began = clock.now
        let position = try #require(session.property("time-pos")?.doubleValue)
        try await eventually("the picture passes the gap", timeout: .seconds(10)) {
            session.property("time-pos")?.doubleValue ?? 0 > 13
        }
        #expect((clock.now - began) / .seconds(1) < 13 - position + 0.5)
        #expect(stream.isArmed)
        if track == 3, start > 6 {
            #expect(session.property("audio-pts")?.doubleValue ?? 0 > 12.5)
            #expect(abs(session.property("avsync")?.doubleValue ?? 10) < 0.15)
        }
    }

    @Test
    func `a seek right after an audio switch lands on its target`() async throws {
        // A local file plays without the seekable packet cache.
        let session = try NativePlaybackSession(options: ["audio": "1", "sid": "no", "sub-auto": "no"])
        defer { session.close() }
        try await session.load(TestPaths.multitrackMedia)

        for (index, target) in [7.5, 3.5, 12.5, 5.5, 16.5, 9.5].enumerated() {
            try session.command(["set", "aid", index.isMultiple(of: 2) ? "2" : "1"])
            try session.command(["seek", String(target), "absolute+exact"])

            // Keyframes are a second apart: without the one before the target, playback lands half a second later.
            try await eventually("decoded frame at \(target) seconds") {
                abs((session.property("time-pos")?.doubleValue ?? -1) - target) < 0.1
                    && session.property("seeking")?.boolValue == false
            }
        }
    }

    @Test(arguments: ["no", "1", "2"])
    func `paused audio selection recovers when the packet cache is full`(initialTrack: String) async throws {
        let session = try NativePlaybackSession(options: [
            "audio": initialTrack,
            "sid": "no",
            "sub-auto": "no",
            "cache": "yes",
            "cache-secs": "20",
            "demuxer-max-bytes": "65536",
            "start": "1",
        ])
        defer { session.close() }
        try await session.load(TestPaths.multitrackMedia)

        try await eventually("packet cache reaches its byte limit") {
            session.property("demuxer-cache-state")?.mapValue?["fw-bytes"]?.integerValue ?? 0 >= 65536
        }

        let position = try #require(session.property("time-pos")?.doubleValue)
        let destination = initialTrack == "1" ? "2" : "1"
        try session.command(["set", "aid", destination])

        try await eventually("new audio decoder produces samples with a full cache") {
            session.property("audio-codec-name")?.stringValue == (destination == "1" ? "aac" : "opus")
                && session.property("audio-params")?.mapValue?["samplerate"]?.integerValue == 48000
        }

        #expect(session.property("pause")?.boolValue == true)
        #expect(session.property("time-pos")?.doubleValue == position)
        try session.command(["set", "pause", "no"])

        try await eventually("audio and video resume together") {
            session.property("audio-pts")?.doubleValue ?? 0 > position + 1
                && session.property("time-pos")?.doubleValue ?? 0 > position + 1
                && abs(session.property("avsync")?.doubleValue ?? 10) < 0.15
        }
    }

    @Test(arguments: [MPVPlayerConfiguration.VideoOutput.sampleBuffer, .metal])
    func `repeated audio codec switches preserve playback and the video renderer`(
        output: MPVPlayerConfiguration.VideoOutput
    ) async throws {
        try await assertAudioSwitching(output: output, audioOutput: "null")
    }

    @Test(
        .tags(.system),
        .enabled(if: ProcessInfo.processInfo.environment["MPVUI_RUN_NATIVE_AUDIO_TESTS"] == "1"),
        arguments: [MPVPlayerConfiguration.VideoOutput.sampleBuffer, .metal]
    )

    func `native audio codec switches preserve playback and the video renderer`(
        output: MPVPlayerConfiguration.VideoOutput
    ) async throws {
        try await assertAudioSwitching(output: output, audioOutput: "avfoundation")
    }

    private func assertAudioSwitching(output: MPVPlayerConfiguration.VideoOutput, audioOutput: String) async throws {
        let fixture = PlaybackFixture(configuration: .init(
            additionalOptions: ["ao": audioOutput, "mute": "yes", "sub-auto": "no", "sid": "1"],
            automaticallyPlays: false,
            videoOutput: output
        ))
        defer { fixture.close() }
        try await fixture.loadPaused(TestPaths.multitrackMedia)

        let player = fixture.player
        player.setDiagnosticsEnabled(true)

        let tracks = player.audioTracks
        try #require(tracks.count == 2)

        let before = await player.lifecycleDiagnostics()

        player.play()
        try await eventually("audio and video are playing") { player.state == .playing }
        try await eventually("requested audio output is active") { player.playbackDiagnostics.audio.output == audioOutput }

        let beforeDrops = player.playbackDiagnostics.outputDroppedFrames

        for index in 0 ..< 8 {
            let track = tracks[(index + 1) % tracks.count]
            let position = player.position
            player.selectTrack(track.id)

            try await eventually("destination audio codec is active") {
                player.audioTracks.first { $0.id == track.id }?.isSelected == true
                    && player.mediaInformation.audioCodec == track.codec
            }

            try await eventually("playback advances after switching audio") { player.position > position + .milliseconds(200) }
        }

        try await eventually("audio and video remain synchronized after repeated switches") {
            abs(player.playbackDiagnostics.audioVideoDriftSeconds ?? 10) < 0.15
        }

        let after = await player.lifecycleDiagnostics()

        print(
            "Audio switches: 8; output: \(output)/\(audioOutput); output drops:",
            beforeDrops as Any,
            "->",
            player.playbackDiagnostics.outputDroppedFrames as Any,
            "A/V drift:",
            player.playbackDiagnostics.audioVideoDriftSeconds as Any
        )

        #expect(after.handlesCreated == before.handlesCreated)
        #expect(after.seekingStateTransitions == before.seekingStateTransitions)
        #expect(player.lastError == nil)
    }

    /// Read little ahead, and keep this much of what was played.
    private func historyOptions(bytes: Int) -> [String: String] {
        [
            "audio": "no",
            "cache-secs": "2",
            "demuxer-donate-buffer": "no",
            "demuxer-max-back-bytes": "\(bytes)",
            "start": "0",
        ]
    }

    private func play(_ session: NativePlaybackSession, to position: Double) async throws {
        try session.command(["set", "speed", "4"])
        try session.command(["set", "pause", "no"])
        try await eventually("playback reaches \(position) s", timeout: .seconds(10)) {
            session.property("time-pos")?.doubleValue ?? 0 > position
        }
        try session.command(["set", "speed", "1"])
    }

    /// Seeks to before what is cached, and reads on until both parts are one.
    private func joinCachedParts(_ session: NativePlaybackSession, from position: Double) async throws {
        func seeks() -> Int64 {
            session.property("demuxer-cache-state")?.mapValue?["debug-low-level-seeks"]?.integerValue ?? 0
        }
        let before = seeks()
        try session.command(["seek", "\(position)", "absolute+exact"])
        try await eventually("the parts of the cache are joined") {
            let state = session.property("demuxer-cache-state")?.mapValue
            let ranges = state?["seekable-ranges"]?.arrayValue
            return abs((session.property("time-pos")?.doubleValue ?? 0) - position) < 0.2
                && state?["idle"]?.boolValue == true
                && ranges?.count == 1
                && ranges?.first?.mapValue?["start"]?.doubleValue ?? 100 <= position
                // Only a join seeks once more, to the end of the later part. Otherwise that part is dropped and read again.
                && seeks() == before + 2
        }
    }

    /// Paused on track 1, with everything up to the end of the file read.
    private func cachingSession(
        _ stream: SeekGatedMediaStream,
        options: [String: String]
    ) async throws -> NativePlaybackSession {
        let session = try NativePlaybackSession(options: [
            "audio": "1",
            "sid": "no",
            "sub-auto": "no",
            "cache": "yes",
            "cache-secs": "60",
            "demuxer-cache-other-tracks": "yes",
            "start": "1",
        ].merging(options) { $1 })
        try session.registerStream(
            protocol: "gated",
            userData: Unmanaged.passUnretained(stream).toOpaque(),
            open: SeekGatedMediaStream.open
        )
        try await session.load(argument: "gated://media.mkv", named: "the gated file")
        try await eventually("the file is cached up to its end") {
            session.property("demuxer-cache-state")?.mapValue?["idle"]?.boolValue == true
        }
        return session
    }

    private func videoCacheDuration(_ session: NativePlaybackSession) -> Double? {
        session.property("demuxer-cache-state")?
            .mapValue?["ts-per-stream"]?
            .arrayValue?
            .first { $0.mapValue?["type"]?.stringValue == "video" }?
            .mapValue?["cache-duration"]?
            .doubleValue
    }
}

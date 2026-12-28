import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.integration, .subtitles), .serialized)
@MainActor
struct MPVSubtitleSwitchingTests {

    enum CachedChange: CaseIterable {

        case playing
        case paused
        case twice
        case offAndOn
        case afterSeek
        case styled
    }

    /// A line that began before the point the last seek read from.
    enum EarlierLine: CaseIterable {

        /// The index has no durations for pictures.
        case picture
        /// More than 10 s before the seek's target, which is as far as mpv looks back.
        case longAgo
        /// The track is turned on more than 10 s after the seek.
        case afterAWhile
        /// The file's index has no subtitles.
        case unlisted
        /// The file's index doesn't say how long they last, and a shorter line began after this one.
        case undated

        var media: String {
            switch self {
            case .picture, .longAgo, .afterAWhile: "subtitles-long.mkv"
            case .unlisted: "subtitles-long-unlisted.mkv"
            case .undated: "subtitles-long-undated.mkv"
            }
        }

        var options: [String: String] {
            switch self {
            case .picture: ["sid": "3", "start": "16.5"]
            case .longAgo: ["sid": "1", "start": "30"]
            case .afterAWhile: ["sid": "no", "start": "25"]
            case .unlisted, .undated: ["sid": "1", "start": "25"]
            }
        }
    }

    /// When subtitles are turned on whose lines are read later, with the player paused by then.
    enum LateLines: CaseIterable {

        case duringPausedSeek
        case beforePause
        case secondBeforePause
    }

    private var shortHistory: [String: String] {
        [
            "cache-secs": "2",
            "demuxer-donate-buffer": "no",
            "demuxer-max-back-bytes": "100000",
        ]
    }

    @Test(arguments: MPVSubtitleRole.allCases)
    func `subtitle preroll keeps buffered audio and video playable`(role: MPVSubtitleRole) async throws {
        let stream = try SeekGatedMediaStream(TestPaths.multitrackMedia)

        let session = try NativePlaybackSession(options: [
            "audio": "auto",
            "sid": "no",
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
        try await eventually("paused playback finishes decoder initialization") { session.consumePlaybackRestart() }

        try await eventually("audio and video are buffered") {
            session.property("demuxer-cache-duration")?.doubleValue ?? 0 > 8
                && session.property("time-pos")?.doubleValue != nil
                && session.property("demuxer-cache-state")?.mapValue?["idle"]?.boolValue == true
        }

        let beforeBytes = try #require(session.property("demuxer-cache-state")?.mapValue?["fw-bytes"]?.integerValue)

        stream.arm()
        try session.command(["set", role.selectionProperty, "1"])
        try await eventually("subtitle refresh seek reaches the delayed source") { stream.isBlocked }

        let buffered = try #require(session.property("demuxer-cache-state")?.mapValue)
        #expect(buffered["fw-bytes"]?.integerValue == beforeBytes)
        #expect(buffered["cache-duration"]?.doubleValue ?? 0 > 8)

        // No source bytes can arrive. Only the A/V packets buffered before the
        // subtitle switch can advance playback through this interval.
        let position = try #require(session.property("time-pos")?.doubleValue)

        try session.command(["set", "pause", "no"])

        try await eventually("video plays from retained packets during subtitle preroll", timeout: .seconds(3)) {
            session.property("time-pos")?.doubleValue ?? 0 > position + 1
        }

        #expect(stream.isBlocked)
        stream.resume()

        try await eventually("subtitle catch-up returns the current cue") {
            MPVTextSubtitleParser.snapshot(from: session.property("sub-text-snapshot")).regions.contains {
                $0.text == "long cue" && $0.role == role
            }
        }

        // A real seek must still reposition both A/V and subtitles.
        try session.command(["set", "pause", "yes"])
        try session.command(["seek", "7", "absolute+exact"])

        try await eventually("explicit seek updates the subtitle and playback time") {
            abs((session.property("time-pos")?.doubleValue ?? 0) - 7) < 0.15
                && MPVTextSubtitleParser.snapshot(from: session.property("sub-text-snapshot")).text == "long cue"
        }

        try session.command(["set", role.selectionProperty, "2"])

        try await eventually("paused track switching displays the destination track") {
            MPVTextSubtitleParser.snapshot(from: session.property("sub-text-snapshot")).text.contains("EN track cue 2")
        }

        try session.command(["set", role.selectionProperty, "no"])

        #expect(MPVTextSubtitleParser.snapshot(from: session.property("sub-text-snapshot")).isEmpty)
    }

    @Test(arguments: MPVSubtitleRole.allCases)
    func `paused subtitle switches recover cues when the packet cache is full`(role: MPVSubtitleRole) async throws {
        let session = try NativePlaybackSession(options: [
            "audio": "auto",
            "sid": "no",
            "sub-auto": "no",
            "sub-text-intercept": "yes",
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

        try session.command(["set", role.selectionProperty, "1"])

        try await eventually("paused subtitle decode progresses despite the full A/V cache") {
            MPVTextSubtitleParser.snapshot(from: session.property("sub-text-snapshot")).text.contains("first cue")
        }
    }

    @Test
    func `switching embedded text subtitles preserves playback`() async throws {
        // A small packet cache keeps unselected subtitle packets behind the
        // demuxer, as in long real files.
        var options = ["sub-auto": "no", "sid": "no", "mute": "yes", "demuxer-max-bytes": "65536"]

        if let log = ProcessInfo.processInfo.environment["MPVUI_SUBTITLE_SWITCH_LOG"] {
            options["log-file"] = log
        }

        let fixture = PlaybackFixture(configuration: .init(
            additionalOptions: options,
            automaticallyPlays: false,
            logLevel: .verbose
        ))
        defer { fixture.close() }

        let player = fixture.player
        var latest = TextSubtitleSnapshot()
        player.setTextSubtitleInterceptionEnabled(true)

        let stream = player.makeTextSubtitleStream()

        let observation = Task { @MainActor in
            for await snapshot in stream {
                latest = snapshot
            }
        }
        defer { observation.cancel() }

        var logs: [String] = []
        player.logHandler = { logs.append("\($0.prefix): \($0.message)") }
        try await fixture.loadPaused(TestPaths.multitrackMedia, at: .seconds(1))

        let tracks = player.subtitleTracks.filter { $0.codec == "subrip" }
        try #require(tracks.count >= 2)
        player.play()
        try await eventually("playback started") { player.state == .playing }
        try await Task.sleep(for: .seconds(1))
        logs.removeAll()

        let before = await player.lifecycleDiagnostics()
        let beforeDiagnostics = player.playbackDiagnostics

        for index in 0 ..< 12 {
            let track = tracks[index % min(tracks.count, 3)]
            let position = player.position
            player.selectSubtitle(track.id)
            try await eventually("subtitle track selected") { player.selectedSubtitle()?.id == track.id }
            try await Task.sleep(for: .milliseconds(400))

            #expect(player.position > position)
            #expect(latest.regions.allSatisfy { $0.trackID == track.id })
        }

        let after = await player.lifecycleDiagnostics()

        print(
            "Subtitle switches: 12; output drops:",
            beforeDiagnostics.outputDroppedFrames as Any,
            "->",
            player.playbackDiagnostics.outputDroppedFrames as Any
        )

        #expect(!logs.contains { $0.contains("Video frame delayed due to waiting on subtitles") })
        #expect(after.handlesCreated == before.handlesCreated)
        #expect(after.seekingStateTransitions == before.seekingStateTransitions)
        #expect(after.bufferingStateTransitions == before.bufferingStateTransitions)
        #expect(player.lastError == nil)
    }

    /// Any seek in the file would wait at the gate for good.
    @Test(arguments: CachedChange.allCases)
    func `a cached subtitle track shows without reading the file again`(change: CachedChange) async throws {
        let stream = try SeekGatedMediaStream(TestPaths.multitrackMedia)
        let session = try await cachingSession(stream, options: ["sid": "1"])
        defer {
            stream.resume()
            withExtendedLifetime(stream) { session.close() }
        }
        stream.arm()
        if change != .paused {
            try session.command(["set", "pause", "no"])
        }
        if change == .afterSeek {
            try session.command(["seek", "13", "absolute+exact"])
            try await eventually("the seek completes") { session.property("time-pos")?.doubleValue ?? 0 > 12.9 }
        }
        try session.command(["set", "sid", change == .styled ? "3" : change == .offAndOn ? "no" : "2"])
        if change == .twice {
            try await eventually("the second track shows") { text(session).contains("EN track") }
        }
        if change == .twice || change == .offAndOn {
            try session.command(["set", "sid", "1"])
        }

        let expected = switch change {
        case .twice, .offAndOn: "long cue"
        case .afterSeek: "EN track cue 3"
        case .styled: "日本語の字幕サンプル"
        case .playing, .paused: "EN track cue 1"
        }
        try await eventually("the subtitle that is on screen shows") { text(session).contains(expected) }
        #expect(stream.isArmed)
    }

    /// The line from 1 to 18 s began more than 10 s ago, and others began after it.
    @Test(arguments: ["2", "no"])
    func `a long line that is cached shows again`(other: String) async throws {
        let stream = try SeekGatedMediaStream(TestPaths.multitrackMedia)
        let session = try await cachingSession(stream, options: ["sid": other == "no" ? "1" : other])
        defer {
            stream.resume()
            withExtendedLifetime(stream) { session.close() }
        }
        stream.arm()
        try session.command(["seek", "14", "absolute+exact"])
        try await eventually("the seek completes") { session.property("time-pos")?.doubleValue ?? 0 > 13.9 }
        try session.command(["set", "sid", other])
        try session.command(["set", "sid", "1"])
        try await eventually("the line shows") { text(session).contains("long cue") }
        #expect(stream.isArmed)
    }

    /// The history starts at about 9 s. The lines before it are over. The seek to 1 s, without subtitles, was 10 s ago.
    @Test
    func `a subtitle track is cached although its past lines are not`() async throws {
        let stream = try SeekGatedMediaStream(TestPaths.multitrackMedia)
        let session = try await cachingSession(stream, options: shortHistory)
        defer {
            stream.resume()
            withExtendedLifetime(stream) { session.close() }
        }
        try await play(session, to: 11)
        #expect(try historyStart(session) > 5)
        stream.arm()
        try session.command(["set", "sid", "2"])
        try await eventually("the next line shows") { text(session).contains("EN track cue 3") }
        #expect(stream.isArmed)
    }

    /// The long line from 1 to 18 s has left the cache.
    @Test
    func `a line that is still on screen is read again when the cache dropped it`() async throws {
        let stream = try SeekGatedMediaStream(TestPaths.multitrackMedia)
        let session = try await cachingSession(stream, options: shortHistory)
        defer {
            stream.resume()
            withExtendedLifetime(stream) { session.close() }
        }
        try await play(session, to: 11)
        #expect(try historyStart(session) > 5)
        stream.arm()
        try session.command(["set", "pause", "yes"])
        try session.command(["set", "sid", "1"])
        try await eventually("the file is read again") { stream.isBlocked }
        stream.resume()
        try await eventually("the line shows") { text(session).contains("long cue") }
    }

    /// The long line began at 1 s. The seek to 5 s didn't look for it, because no subtitles were selected.
    @Test
    func `a line that a seek without subtitles may have missed is read again`() async throws {
        let stream = try SeekGatedMediaStream(TestPaths.multitrackMedia)
        let session = try await cachingSession(stream, options: ["start": "5"])
        defer {
            stream.resume()
            withExtendedLifetime(stream) { session.close() }
        }
        stream.arm()
        try session.command(["set", "sid", "1"])
        try await eventually("the file is read again") { stream.isBlocked }
        stream.resume()
        try await eventually("the line shows") { text(session).contains("long cue") }
    }

    @Test(arguments: EarlierLine.allCases)
    func `a line that began before the seek shows`(line: EarlierLine) async throws {
        let stream = try SeekGatedMediaStream(TestPaths.testMedia(line.media))
        let session = try await cachingSession(stream, options: line.options)
        defer { withExtendedLifetime(stream) { session.close() } }
        if line == .afterAWhile {
            try await play(session, to: 36)
            try session.command(["set", "pause", "yes"])
        }
        try session.command(["set", "sid", line == .picture ? "4" : "2"])
        try await eventually("the line shows") {
            try line == .picture ? showsPicture(session) : text(session).contains("long line")
        }
    }

    /// The line and the picture began before 18 s. The file doesn't say yet what the seek missed.
    @Test(arguments: ["1", "4"])
    func `a line shows when the track changes before the seek returned`(sid: String) async throws {
        let stream = try SeekGatedMediaStream(TestPaths.testMedia("subtitles-long.mkv"))
        let session = try await cachingSession(stream, options: ["cache-secs": "5", "start": "30"])
        defer {
            stream.resume()
            withExtendedLifetime(stream) { session.close() }
        }
        stream.arm()
        try session.command(["seek", "18.5", "absolute+exact"])
        try await eventually("the seek waits") { stream.isBlocked }
        try session.command(["set", "sid", sid])
        try await Task.sleep(for: .milliseconds(200))
        #expect(stream.isBlocked)
        stream.resume()
        try await eventually("the line shows") {
            try sid == "4" ? showsPicture(session) : text(session).contains("talk 17")
        }
    }

    /// The largest track is dropped, so the parts of the cache from 16 and 5 s on are read without it. Then it's kept again.
    @Test
    func `a part of the cache read without a track misses its lines`() async throws {
        let stream = try SeekGatedMediaStream(TestPaths.testMedia("subtitles-long.mkv"))
        let session = try await cachingSession(stream, options: [
            "cache-secs": "5",
            "demuxer-donate-buffer": "no",
            "demuxer-max-back-bytes": "1",
            "start": "36",
        ])
        defer {
            stream.resume()
            withExtendedLifetime(stream) { session.close() }
        }
        try session.command(["set", "demuxer-max-back-bytes", "50000000"])
        for position in [16.5, 5] {
            try session.command(["seek", "\(position)", "absolute+exact"])
            try await eventually("the cache is filled from \(position) s on") {
                abs((session.property("time-pos")?.doubleValue ?? 0) - position) < 0.2
                    && session.property("demuxer-cache-time")?.doubleValue ?? 0 > position + 4
                    && session.property("demuxer-cache-state")?.mapValue?["idle"]?.boolValue == true
            }
        }
        try session.command(["set", "sid", "2"])
        try session.command(["seek", "18.5", "absolute+exact"])
        try await eventually("the seek completes") { abs((session.property("time-pos")?.doubleValue ?? 0) - 18.5) < 0.2 }
        try session.command(["set", "sid", "1"])
        try await eventually("the line shows") { text(session).contains("talk 17") }
    }

    /// In the file the line at 1 s comes after packets of the picture with a later time, which say nothing about it.
    @Test
    func `a line shows that comes after later pictures in the file`() async throws {
        let contents = try Data(contentsOf: TestPaths.multitrackMedia)
        let line = try #require(contents.range(of: Data("EN track cue 1".utf8))).lowerBound
        let stream = try SyntheticCacheStream(contents: contents)
        let session = try NativePlaybackSession(options: [
            "sid": "no",
            "start": "1",
            "cache": "yes",
            "demuxer-seekable-cache": "no",
            // Lines of the other tracks would come just before this one, with its time.
            "demuxer-cache-other-tracks": "no",
            "stream-buffer-size": "4096",
        ])
        defer {
            stream.release()
            session.close()
            withExtendedLifetime(stream) {}
        }
        try session.registerStream(
            protocol: "held",
            userData: Unmanaged.passUnretained(stream).toOpaque(),
            open: SyntheticCacheStream.open
        )
        try await session.load(argument: "held://media.mkv", named: "the held file")
        // mpv asks for lines anyway as long as a track was never turned on.
        for sid in ["1", "3", "2", "no"] {
            try session.command(["set", "sid", sid])
            try await eventually("track \(sid)") { text(session).isEmpty == (sid == "no") }
        }
        try await eventually("the file is read") { session.property("demuxer-cache-idle")?.boolValue == true }

        stream.hold(at: Int64(line))
        try session.command(["set", "sid", "2"])
        try await eventually("the file is read up to the line") { stream.isWaiting }
        try await Task.sleep(for: .milliseconds(200))
        #expect(text(session).isEmpty)
        stream.release()
        try await eventually("the line shows") { text(session).contains("EN track cue 1") }
    }

    /// There is no playback time then.
    @Test
    func `subtitles show over an image without sound`() async throws {
        let session = try NativePlaybackSession(options: ["vo": "libmpv", "sub-auto": "no"])
        defer { session.close() }
        let screen = try SoftwareScreen(session)
        defer { screen.close() }
        try session.command(["loadfile", TestPaths.testMedia("image-webp-still.webp").path])
        try await eventually("the image shows") {
            screen.update()
            return screen.drawings > 0 && session.property("time-pos")?.doubleValue == 0
        }
        try await Task.sleep(for: .milliseconds(200))
        let image = screen.picture

        try session.command(["sub-add", "memory://1\n00:00:00,000 --> 00:01:00,000\nThe line\n", "select"])
        try await eventually("the line shows") { screen.picture != image }
        try session.command(["set", "sid", "no"])
        try await eventually("the line goes") { screen.picture == image }
        try session.command(["set", "sid", "1"])
        try await eventually("the line shows again") { screen.picture != image }
    }

    /// mpv counts a line with an effect as updated each time it is asked for.
    @Test
    func `a line with an effect isn't drawn again and again while paused`() async throws {
        let session = try NativePlaybackSession(options: ["vo": "libmpv", "sid": "no", "sub-auto": "no", "start": "2"])
        defer { session.close() }
        let screen = try SoftwareScreen(session)
        defer { screen.close() }
        try session.command(["loadfile", TestPaths.multitrackMedia.path])
        try await eventually("the picture shows") {
            screen.update()
            return session.property("seeking")?.boolValue == false && screen.drawings > 0
        }
        let picture = screen.picture
        try session.command(["sub-add", "memory://" + """
        [Script Info]
        ScriptType: v4.00+

        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:00.00,0:00:10.00,Default,,0,0,0,fx,The line
        """, "select"])
        try await eventually("the line shows") { screen.picture != picture }
        try await Task.sleep(for: .milliseconds(200))
        screen.update()

        let before = screen.drawings
        for round in 1 ... 20 {
            try session.command(["set", "user-data/round", String(round)])
            try await Task.sleep(for: .milliseconds(20))
            screen.update()
        }
        #expect(screen.drawings - before <= 1)
    }

    /// The picture has ended, and none follows that would show the line.
    @Test
    func `a line that comes at the end of the file shows`() async throws {
        let stream = try SeekGatedMediaStream(TestPaths.multitrackMedia)
        let session = try NativePlaybackSession(options: [
            "vo": "libmpv",
            "sid": "no",
            "sub-auto": "no",
            "start": "19.2",
            "end": "19.5",
            "cache": "yes",
            "demuxer-seekable-cache": "no",
            "stream-buffer-size": "4096",
        ])
        let screen = try SoftwareScreen(session)
        defer {
            stream.resume()
            screen.close()
            withExtendedLifetime(stream) { session.close() }
        }
        try session.registerStream(
            protocol: "gated",
            userData: Unmanaged.passUnretained(stream).toOpaque(),
            open: SeekGatedMediaStream.open
        )
        try session.command(["loadfile", "gated://media.mkv"])
        try await eventually("the picture shows") {
            screen.update()
            return session.property("seeking")?.boolValue == false && screen.drawings > 0
        }
        try session.command(["set", "pause", "no"])
        try await eventually("the end") {
            screen.update()
            return session.property("eof-reached")?.boolValue == true
        }
        try await Task.sleep(for: .milliseconds(200))
        let picture = screen.picture

        stream.arm()
        try session.command(["set", "sid", "1"])
        try await eventually("the lines are read again") { stream.isBlocked }
        try await Task.sleep(for: .milliseconds(200))
        #expect(screen.picture == picture)
        stream.resume()
        try await eventually("the line shows") { screen.picture != picture }
    }

    /// Playback restarts only with the sound, but the picture is there before it.
    @Test
    func `a line doesn't wait for the sound of a paused seek`() async throws {
        let sound = try SeekGatedMediaStream(TestPaths.testMedia("audio-ac3-5.1.mka"))
        let stream = try SeekGatedMediaStream(TestPaths.multitrackMedia)
        let session = try NativePlaybackSession(options: [
            "vo": "libmpv",
            "sid": "no",
            "start": "9",
            "cache": "yes",
            "demuxer-seekable-cache": "no",
            "stream-buffer-size": "4096",
        ])
        let screen = try SoftwareScreen(session)
        defer {
            sound.resume()
            stream.resume()
            screen.close()
            withExtendedLifetime((sound, stream)) { session.close() }
        }
        for (name, source) in [("sound", sound), ("gated", stream)] {
            try session.registerStream(
                protocol: name,
                userData: Unmanaged.passUnretained(source).toOpaque(),
                open: SeekGatedMediaStream.open
            )
        }
        try session.command(["loadfile", "gated://media.mkv"])
        try await eventually("the picture shows") {
            screen.update()
            return session.property("seeking")?.boolValue == false && screen.drawings > 0
        }
        // mpv asks for lines anyway as long as a track was never turned on.
        for sid in ["1", "3", "2", "no"] {
            try session.command(["set", "sid", sid])
            try await eventually("track \(sid)") { text(session).isEmpty == (sid == "no") }
        }
        try session.command(["audio-add", "sound://media.mka"])
        try await eventually("the sound is ready") {
            screen.update()
            return session.property("seeking")?.boolValue == false && sound.isAtEnd
        }

        let old = screen.picture
        sound.arm()
        try session.command(["seek", "5.5", "absolute+exact"])
        try await eventually("the new picture shows while the sound waits") { screen.picture != old && sound.isBlocked }
        try await Task.sleep(for: .milliseconds(200))
        let picture = screen.picture
        stream.arm()
        try session.command(["set", "sid", "1"])
        try await eventually("the lines are read again") { stream.isBlocked }
        stream.resume()
        try await eventually("the line shows") { screen.picture != picture }
        #expect(sound.isBlocked)
    }

    @Test(arguments: LateLines.allCases)
    func `lines that are read once the player is paused show`(when: LateLines) async throws {
        let sound = try SeekGatedMediaStream(TestPaths.testMedia("audio-ac3-5.1.mka"))
        let stream = try SeekGatedMediaStream(TestPaths.multitrackMedia)
        let session = try await cachingSession(stream, options: ["demuxer-seekable-cache": "no"])
        defer {
            sound.resume()
            stream.resume()
            withExtendedLifetime((sound, stream)) { session.close() }
        }
        // mpv asks for lines anyway as long as a track was never turned on.
        for sid in ["1", "3", "2"] {
            try session.command(["set", "sid", sid])
            try await eventually("a line of track \(sid) shows") { !text(session).isEmpty }
        }
        let property = when == .secondBeforePause ? "secondary-sid" : "sid"
        if property == "sid" {
            try session.command(["set", "sid", "no"])
        }

        if when == .duringPausedSeek {
            // Playback restarts only with the sound, which comes from a file of its own.
            try session.registerStream(
                protocol: "sound",
                userData: Unmanaged.passUnretained(sound).toOpaque(),
                open: SeekGatedMediaStream.open
            )
            try session.command(["seek", "9", "absolute+exact"])
            try session.command(["audio-add", "sound://media.mka"])
            try await eventually("the sound is ready") {
                session.property("seeking")?.boolValue == false && sound.isAtEnd
            }
            sound.arm()
            try session.command(["seek", "5.5", "absolute+exact"])
            try await eventually("the sound waits") { sound.isBlocked }
            try await Task.sleep(for: .milliseconds(200))
        } else {
            try session.command(["set", "pause", "no"])
            try await eventually("playback") { session.property("time-pos")?.doubleValue ?? 0 > 1.5 }
        }

        stream.arm()
        try session.command(["set", property, "1"])
        try await eventually("the lines are read again") { stream.isBlocked }
        try session.command(["set", "pause", "yes"])
        try await Task.sleep(for: .milliseconds(200))
        #expect((session.property("seeking")?.boolValue == true) == (when == .duringPausedSeek))
        sound.resume()
        try await eventually("playback has restarted") { session.property("seeking")?.boolValue == false }
        stream.resume()

        try await eventually("the line shows") {
            session.property(when == .secondBeforePause ? "secondary-sub-text" : "sub-text")?.stringValue?.contains("long cue") == true
        }
        #expect(session.property("pause")?.boolValue == true)
    }

    /// The later part ends at about 40 s, and its last line began at 37 s. After the join the file is read on from 38 s
    /// or later, so the first line to come is a new one.
    @Test(arguments: [true, false])
    func `the first line after two joined parts shows`(staysSelected: Bool) async throws {
        let stream = try SeekGatedMediaStream(TestPaths.testMedia("subtitles-long-unlisted.mkv"))
        let session = try await cachingSession(stream, options: [
            "cache-secs": "10",
            // A selected track would make the demuxer read from 1 s earlier, where the last line comes once more.
            "demuxer-mkv-subtitle-preroll-secs": "0",
            "start": "29.6",
            "sid": staysSelected ? "1" : "no",
        ])
        defer {
            stream.resume()
            withExtendedLifetime(stream) { session.close() }
        }
        let end = try #require(session.property("demuxer-cache-time")?.doubleValue)
        #expect(end > 39 && end < 41)
        #expect(try await cachedParts(session, from: [22.5, 33.5]) == 1)
        try session.command(["seek", "42.5", "absolute+exact"])
        try await eventually("the seek completes") { abs((session.property("time-pos")?.doubleValue ?? 0) - 42.5) < 0.2 }
        try session.command(["set", "sid", "1"])
        try await eventually("the line shows") { text(session).contains("talk 41") }
    }

    /// The track is read again from about 9.5 s on, and only gets to 13 s before a seek leaves that part.
    @Test
    func `a track that was only read halfway is read again`() async throws {
        let contents = try Data(contentsOf: TestPaths.testMedia("subtitles-long-unlisted.mkv"))
        let line = try #require(contents.range(of: Data("talk 13".utf8))).lowerBound
        let stream = try SyntheticCacheStream(contents: contents)
        let session = try NativePlaybackSession(options: [
            "sid": "no",
            "sub-auto": "no",
            "cache": "yes",
            "cache-secs": "10",
            "stream-buffer-size": "4096",
            "demuxer-cache-other-tracks": "yes",
            "start": "20.5",
        ])
        defer {
            stream.release()
            session.close()
            withExtendedLifetime(stream) {}
        }
        try session.registerStream(
            protocol: "held",
            userData: Unmanaged.passUnretained(stream).toOpaque(),
            open: SyntheticCacheStream.open
        )
        try await session.load(argument: "held://media.mkv", named: "the held file")
        try await eventually("the cache is filled") {
            session.property("demuxer-cache-state")?.mapValue?["idle"]?.boolValue == true
        }

        stream.hold(at: Int64(line))
        try session.command(["set", "sid", "1"])
        try await eventually("the track is read up to 13 s") { stream.isWaiting }
        try session.command(["seek", "40.5", "absolute+exact"])
        try await eventually("the seek starts") { session.property("seeking")?.boolValue == true }
        try await Task.sleep(for: .milliseconds(200))
        stream.release()
        #expect(try await cachedParts(session, from: [40.5, 27.5]) == 2)

        try session.command(["set", "sid", "no"])
        try session.command(["set", "sid", "1"])
        try await eventually("the line shows") { text(session).contains("talk 25") }
    }

    /// The index says that no line of the track began before 25 s and is still on screen.
    @Test
    func `a seek without subtitles that missed none needs nothing read again`() async throws {
        let stream = try SeekGatedMediaStream(TestPaths.testMedia("subtitles-long.mkv"))
        let session = try await cachingSession(stream, options: ["start": "25.5"])
        defer {
            stream.resume()
            withExtendedLifetime(stream) { session.close() }
        }
        stream.arm()
        try session.command(["set", "sid", "1"])
        try await eventually("the line shows") { text(session).contains("talk 25") }
        #expect(stream.isArmed)
    }

    /// The index doesn't list the subtitles, but nothing comes before the start.
    @Test
    func `a seek to the start misses no subtitle`() async throws {
        let stream = try SeekGatedMediaStream(TestPaths.testMedia("subtitles-long-unlisted.mkv"))
        let session = try await cachingSession(stream, options: ["cache-secs": "10", "start": "25"])
        defer {
            stream.resume()
            withExtendedLifetime(stream) { session.close() }
        }
        try session.command(["seek", "0", "absolute+exact"])
        try session.command(["set", "pause", "no"])
        try await eventually("playback starts over and the cache is filled") {
            1.2 ... 3.5 ~= session.property("time-pos")?.doubleValue ?? 0
                && session.property("demuxer-cache-state")?.mapValue?["idle"]?.boolValue == true
        }
        stream.arm()
        try session.command(["set", "sid", "1"])
        try await eventually("the line shows") { text(session).contains("talk 1") }
        #expect(stream.isArmed)
    }

    /// No line began in the last second of that part. The other one is apart from it, or they are joined.
    @Test(arguments: [31, 13])
    func `a subtitle track stays cached in a part of the cache that is played again`(other: Double) async throws {
        let stream = try SeekGatedMediaStream(TestPaths.testMedia("subtitles-long.mkv"))
        let session = try await cachingSession(stream, options: ["cache-secs": "10"])
        defer {
            stream.resume()
            withExtendedLifetime(stream) { session.close() }
        }
        #expect(try await cachedParts(session, from: [other, 5.5]) == (other == 13 ? 1 : 2))
        stream.arm()
        try session.command(["set", "sid", "1"])
        try await eventually("the line shows") { text(session).contains("talk 5") }
        #expect(stream.isArmed)
    }

    /// The part from 16 s on had the line from 17 to 45 s. The part from 24 s on, which it reached, didn't.
    @Test(arguments: [18.5, 27.5])
    func `a line shows after two parts of the cache were joined`(position: Double) async throws {
        let stream = try SeekGatedMediaStream(TestPaths.testMedia("subtitles-long.mkv"))
        let session = try await cachingSession(stream, options: ["cache-secs": "10", "start": "24.5"])
        defer {
            stream.resume()
            withExtendedLifetime(stream) { session.close() }
        }
        #expect(try await cachedParts(session, from: [16.5]) == 1)
        stream.arm()
        try session.command(["seek", "\(position)", "absolute+exact"])
        try await eventually("the seek completes") {
            abs((session.property("time-pos")?.doubleValue ?? 0) - position) < 0.2
        }
        #expect(stream.isArmed)
        stream.resume()
        try session.command(["set", "sid", "2"])
        try await eventually("the line shows") { text(session).contains("long line") }
    }

    /// The later part was read again from 29 s on, so it lost the line from 22 to 24 s.
    @Test(arguments: [true, false])
    func `a line that the later part lost shows after they were joined`(staysSelected: Bool) async throws {
        let stream = try SeekGatedMediaStream(TestPaths.testMedia("subtitles-long.mkv"))
        let session = try await cachingSession(stream, options: ["start": "20.5"])
        defer {
            stream.resume()
            withExtendedLifetime(stream) { session.close() }
        }
        try session.command(["seek", "40", "absolute+exact"])
        stream.arm()
        try session.command(["set", "sid", "2"])
        try await eventually("the file is read again") { stream.isBlocked }
        stream.resume()
        try await eventually("the file has been read again") {
            let state = session.property("demuxer-cache-state")?.mapValue
            return state?["debug-seeking"] == nil && state?["idle"]?.boolValue == true
        }
        if !staysSelected {
            try session.command(["set", "sid", "no"])
        }
        #expect(try await cachedParts(session, from: [10]) == 1)
        try session.command(["seek", "23", "absolute+exact"])
        try session.command(["set", "sid", "no"])
        try session.command(["set", "sid", "2"])
        try await eventually("the short line shows") { text(session).contains("short line") }
    }

    /// The lines that were cached before it were dropped. They are over.
    @Test
    func `the selected subtitles are cached again after the video was read again`() async throws {
        let stream = try SeekGatedMediaStream(TestPaths.testMedia("subtitles-long.mkv"))
        let session = try await cachingSession(stream, options: [
            "cache-secs": "5",
            "sid": "1",
            "speed": "4",
            "start": "5.5",
        ])
        defer {
            stream.resume()
            withExtendedLifetime(stream) { session.close() }
        }
        try session.command(["set", "vid", "no"])
        try session.command(["set", "vid", "1"])
        try await play(session, to: 14)
        try session.command(["set", "pause", "yes"])
        stream.arm()
        try session.command(["set", "sid", "no"])
        try session.command(["set", "sid", "1"])
        try await eventually("the line shows") { text(session).contains("talk 13") }
        #expect(stream.isArmed)
    }

    /// The second PGS track. Its packets have no duration.
    @Test
    func `a cached picture subtitle shows without reading the file again`() async throws {
        let stream = try SeekGatedMediaStream(TestPaths.testMedia("subtitles.mkv"))
        let session = try await cachingSession(stream, options: ["sid": "2"])
        defer {
            stream.resume()
            withExtendedLifetime(stream) { session.close() }
        }
        stream.arm()
        try session.command(["set", "sid", "no"])
        #expect(try !showsPicture(session))
        try session.command(["set", "sid", "5"])
        try await eventually("the picture shows") { try showsPicture(session) }
        #expect(stream.isArmed)
    }

    /// It was cleared at 4 s, before the history starts. Nothing follows.
    @Test
    func `a picture subtitle that is over needs nothing read again`() async throws {
        let stream = try SeekGatedMediaStream(TestPaths.testMedia("subtitles.mkv"))
        let session = try await cachingSession(stream, options: [
            "cache-secs": "1",
            "demuxer-donate-buffer": "no",
            "demuxer-max-back-bytes": "20000",
            "sid": "2",
        ])
        defer {
            stream.resume()
            withExtendedLifetime(stream) { session.close() }
        }
        try await play(session, to: 7)
        #expect(try historyStart(session) > 4.5)
        stream.arm()
        try session.command(["set", "sid", "5"])
        try await eventually("playback goes on") { session.property("time-pos")?.doubleValue ?? 0 > 8 }
        #expect(try !showsPicture(session))
        #expect(stream.isArmed)
    }

    private func text(_ session: NativePlaybackSession) -> String {
        session.property("sub-text")?.stringValue ?? ""
    }

    private func showsPicture(_ session: NativePlaybackSession) throws -> Bool {
        let frame = try #require(try session.command(["screenshot-raw", "subtitles", "rgba"])?.mapValue)
        let stride = try Int(#require(frame["stride"]?.integerValue))
        guard case let .data(pixels) = frame["data"] else { throw CocoaError(.fileReadCorruptFile) }

        // White in the picture, dark in the film.
        return pixels[576 * stride + 128 * 4] > 192
    }

    private func historyStart(_ session: NativePlaybackSession) throws -> Double {
        let ranges = try #require(session.property("demuxer-cache-state")?.mapValue?["seekable-ranges"]?.arrayValue)
        return try #require(ranges.last?.mapValue?["start"]?.doubleValue)
    }

    /// It stays fast: a change of the speed seeks.
    private func play(_ session: NativePlaybackSession, to position: Double) async throws {
        try session.command(["set", "speed", "4"])
        try session.command(["set", "pause", "no"])
        try await eventually("playback reaches \(position) s", timeout: .seconds(10)) {
            session.property("time-pos")?.doubleValue ?? 0 > position
        }
    }

    /// Seeks to each position and fills the cache there. Returns how many parts the cache has then.
    private func cachedParts(_ session: NativePlaybackSession, from positions: [Double]) async throws -> Int {
        for position in positions {
            try session.command(["seek", "\(position)", "absolute+exact"])
            try await eventually("the cache is filled from \(position) s on") {
                abs((session.property("time-pos")?.doubleValue ?? 0) - position) < 0.2
                    && session.property("demuxer-cache-time")?.doubleValue ?? 0 > position + 9
                    && session.property("demuxer-cache-state")?.mapValue?["idle"]?.boolValue == true
            }
        }
        return session.property("demuxer-cache-state")?.mapValue?["seekable-ranges"]?.arrayValue?.count ?? 0
    }

    /// Paused, with as much read as `cache-secs` allows.
    private func cachingSession(
        _ stream: SeekGatedMediaStream,
        options: [String: String]
    ) async throws -> NativePlaybackSession {
        let session = try NativePlaybackSession(options: [
            "sid": "no",
            "sub-auto": "no",
            "cache": "yes",
            "cache-secs": "60",
            // A small file would fit in the default one, and reading it again would need no seek.
            "stream-buffer-size": "4096",
            "demuxer-cache-other-tracks": "yes",
            "start": "1",
        ].merging(options) { $1 })
        try session.registerStream(
            protocol: "gated",
            userData: Unmanaged.passUnretained(stream).toOpaque(),
            open: SeekGatedMediaStream.open
        )
        try await session.load(argument: "gated://media.mkv", named: "the gated file")
        try await eventually("the cache is filled") {
            session.property("demuxer-cache-state")?.mapValue?["idle"]?.boolValue == true
        }
        return session
    }
}

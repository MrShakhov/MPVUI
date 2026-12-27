#if os(macOS) || os(iOS) || os(tvOS)
import Foundation
import Libmpv
@testable import MPVCore
@testable import MPVUI
import Testing

/// Opens the real system audio route with playback muted. Run explicitly on a
/// Mac or physical Apple device. Advancing clocks do not establish audibility.
@Suite(.tags(.system), .serialized, .enabled(
    if: ProcessInfo.processInfo.environment["MPVUI_RUN_NATIVE_AUDIO_TESTS"] == "1"
))

@MainActor
struct MPVNativeAudioIntegrationTests {

    private typealias Session = NativeAudioSession

    @Test(.enabled(
        if: ProcessInfo.processInfo.environment["MPVUI_DOLBY_AUDIO_REFERENCE"] != nil,
        "Set MPVUI_DOLBY_AUDIO_REFERENCE to a verified E-AC-3/JOC file or URL."
    ), arguments: MPVAudioConfiguration.DolbyDecoding.allCases)
    func `reference Dolby audio initializes and recovers to PCM`(policy: MPVAudioConfiguration.DolbyDecoding) async throws {
        let location = try #require(ProcessInfo.processInfo.environment["MPVUI_DOLBY_AUDIO_REFERENCE"])
        let url: URL = if location.hasPrefix("https://") || location.hasPrefix("http://") {
            try #require(URL(string: location))
        } else if location.hasPrefix("/") {
            URL(fileURLWithPath: location)
        } else {
            try TestPaths.testMedia(location)
        }
        if url.isFileURL {
            try #require(
                FileManager.default.fileExists(atPath: url.path),
                "Reference audio must be accessible to the test process: \(location)"
            )
        }
        let audio = try Session(options: MPVAudioConfiguration(dolbyDecoding: policy).mpvOptions)
        defer { audio.close() }
        try await audio.load(url)
        try await audio.wait("reference audio clock starts") { audio.number("audio-pts") > 0.5 }
        let position = audio.number("audio-pts")
        if policy == .automatic {
            try audio.set("speed", "1.25")
        }
        try await audio.wait("reference plays through PCM") {
            audio.node("avfoundation-audio-spatialization")?.mapValue?["path"] == .string("sample-buffer")
                && audio.number("audio-pts") > position + 0.2
        }
    }

    @Test(arguments: MPVAudioConfiguration.DolbyDecoding.allCases, MPVAudioConfiguration.Spatialization.allCases)
    func `public audio configuration reaches Apple without a video view`(
        decoding: MPVAudioConfiguration.DolbyDecoding,
        spatialization: MPVAudioConfiguration.Spatialization
    ) async throws {
        try await checkPublicConfiguration(
            "audio-eac3-atmos-flag.mka",
            decoding: decoding,
            spatialization: spatialization,
            isCompressed: decoding == .automatic
        )
    }

    @Test(arguments: ["audio-eac3-5.1.mka", "audio-ac3-5.1.mka"])
    func `automatic Dolby decoding plays tracks without Atmos through PCM`(fixture: String) async throws {
        try await checkPublicConfiguration(fixture, decoding: .automatic, spatialization: .automatic, isCompressed: false)
    }

    @Test(arguments: MPVAudioConfiguration.DolbyDecoding.allCases, ["ac3", "eac3"])
    func `configured Dolby policy preserves surround source layout`(
        policy: MPVAudioConfiguration.DolbyDecoding,
        codec: String
    ) async throws {
        let audio = try Session(options: MPVAudioConfiguration(dolbyDecoding: policy).mpvOptions)
        defer { audio.close() }
        try await audio.load(TestPaths.testMedia("audio-\(codec)-5.1.mka"))
        try await audio.wait("surround audio starts") { audio.number("audio-pts") > 0.2 }

        #expect(audio.number("current-tracks/audio/demux-channel-count") == 6)

        let native = try #require(audio.node("avfoundation-audio-spatialization")?.mapValue)
        #expect(native["allows-multichannel"] == .bool(true))

        #expect(native["path"] == .string("sample-buffer"))
        #expect(audio.number("audio-out-params/channel-count") == 6)
        #expect(!audio.string("audio-out-params/format").contains("spdif"))
    }

    @Test(arguments: ["all", "multichannel", "no"], ["mono", "stereo", "5.1", "7.1"])
    func `PCM keeps speaker layouts and reads back Apple spatialization policy`(policy: String, layout: String) async throws {
        let audio = try Session(options: ["ao-avfoundation-spatial-audio": policy])
        defer {
            audio.close()
        }

        try await audio.load(TestPaths.testMedia("audio-pcm-\(layout).mka"))
        try await audio.wait("PCM native renderer") { audio.number("audio-pts") > 0.2 }

        let fields = try #require(audio.node("avfoundation-audio-spatialization")?.mapValue)

        #expect(fields["path"] == .string("sample-buffer"))
        #expect(fields["allows-stereo"] == .bool(policy == "all"))
        #expect(fields["allows-multichannel"] == .bool(policy != "no"))
        #if os(macOS)
        #expect(fields["route-spatial-enabled"] == nil) // No equivalent public macOS route API.
        #endif

        let count = try #require(["mono": 1.0, "stereo": 2.0, "5.1": 6.0, "7.1": 8.0][layout])

        #expect(audio.number("audio-out-params/channel-count") == count)
    }

    @Test(arguments: ["all", "multichannel", "no"], ["audio-ac3-stereo.mka", "audio-eac3-stereo.mka"])
    func `Dolby item spatialization survives seek recreation`(policy: String, fixture: String) async throws {
        let audio = try Session(options: ["audio-spdif": "ac3,eac3", "ao-avfoundation-spatial-audio": policy])
        defer { audio.close() }
        try await audio.load(TestPaths.testMedia(fixture))
        try await audio.wait("native Dolby item") { audio.number("audio-pts") > 0.2 }

        for seek in [false, true] {
            if seek {
                let starts = audio.nativeClockStarts

                try await audio.pauseAndSeek(to: 1.5)
                try audio.set("pause", "no")

                try await audio.wait("recreated native Dolby item") {
                    audio.nativeClockStarts > starts && audio.number("audio-pts") > 1.7
                }
            }

            let fields = try #require(audio.node("avfoundation-audio-spatialization")?.mapValue)
            #expect(fields["path"] == .string("avplayer"))
            #expect(fields["allows-stereo"] == .bool(policy == "all"))
            #expect(fields["allows-multichannel"] == .bool(policy != "no"))
        }
    }

    @Test(arguments: ["speed", "pitch", "volume", "af"], [false, true])
    func `Dolby recovers to PCM for audio processing`(option: String, duringPlayback: Bool) async throws {
        let value = option == "volume" ? "150" : option == "af" ? "lavfi=[volume=0.5]" : "1.25"
        var options = ["audio-spdif": "ac3,eac3", "ao": "avfoundation,"]

        if !duringPlayback {
            options[option] = value
        }

        // Muted even when amplification is the setting under test.
        options["mute"] = "yes"

        let audio = try Session(options: options)
        defer { audio.close() }
        try await audio.load(TestPaths.testMedia("audio-eac3-stereo.mka"))

        var previousPosition: Double?

        if duringPlayback {
            try await audio.wait("compressed start") { audio.nativeClockStarts > 0 }
            previousPosition = audio.number("time-pos")
            try audio.set(option, value)
        }

        try await audio.wait("processing uses spatializable PCM") {
            audio.string("current-ao") == "avfoundation"
                && !audio.string("audio-out-params/format").contains("spdif")
                && audio.number("audio-pts") > 0.2
        }

        #expect(audio.node("avfoundation-audio-spatialization")?.mapValue?["allows-stereo"] == .bool(true))

        if !duringPlayback {
            audio.drainEvents()
            #expect(audio.logs.contains("native audio processing starts with decoded PCM"))
            #expect(!audio.logs.contains("native Dolby processing requires decoded PCM"))
            #expect(audio.logs.components(separatedBy: "Trying audio driver 'avfoundation'").count - 1 == 1)
        }

        if let previousPosition {
            #expect(
                abs(audio.number("time-pos") - previousPosition) < 2,
                "PCM recovery must resume near the audible position, not the buffered read head"
            )
        }
    }

    @Test
    func `processing transition preserves a pending paused user seek`() async throws {
        let audio = try Session(options: ["audio-spdif": "ac3,eac3", "mute": "yes"])
        defer { audio.close() }
        try await audio.load(TestPaths.testMedia("audio-eac3-stereo.mka"))
        try await audio.wait("compressed output starts") { audio.nativeClockStarts > 0 }
        try await audio.pauseAndSeek(to: 1)
        try audio.set("speed", "1.25")
        try audio.command(["seek", "3", "absolute+exact"])
        try await audio.wait("PCM honors the paused user destination") {
            audio.string("current-ao") == "avfoundation"
                && !audio.string("audio-out-params/format").contains("spdif")
                && audio.string("pause") == "yes"
                && abs(audio.number("time-pos") - 3) < 0.15
        }
        #expect(audio.string("pause") == "yes")
    }

    @Test(arguments: ["avfoundation", "avfoundation,"])
    func `initial processing avoids compressed output initialization`(output: String) async throws {
        let audio = try Session(options: ["ao": output, "audio-spdif": "ac3,eac3", "speed": "1.25", "mute": "yes"])
        defer { audio.close() }
        try await audio.load(TestPaths.testMedia("audio-eac3-stereo.mka"), resume: false)
        audio.drainEvents()
        #expect(!audio.string("audio-out-params/format").contains("spdif"))
        #expect(audio.node("avfoundation-audio-spatialization")?.mapValue?["path"] == .string("sample-buffer"))
        #expect(audio.logs.contains("native audio processing starts with decoded PCM"))
        #expect(audio.logs.components(separatedBy: "Trying audio driver 'avfoundation'").count - 1 == 1)
        #expect(audio.string("pause") == "yes")
    }

    @Test(arguments: ["audio-ac3-stereo.mka", "audio-eac3-stereo.mka"])
    func `compressed transport and EOF`(_ fixture: String) async throws {
        let audio = try Session(options: [
            "audio-spdif": "ac3,eac3",
        ])

        let format = fixture.contains("eac3") ? "spdif-eac3" : "spdif-ac3"
        defer { audio.close() }
        try await audio.load(TestPaths.testMedia(fixture))

        try await audio.wait("compressed output and advancing Apple audio clock") {
            audio.string("current-ao") == "avfoundation"
                && audio.string("audio-out-params/format") == format
                && audio.number("audio-pts") > 0.3
                && audio.nativeClockStarts > 0
        }

        let initialClockStarts = audio.nativeClockStarts

        try await audio.pauseAndSeek(to: 1.5)
        try audio.set("pause", "no")

        try await audio.wait("compressed post-seek clock") {
            audio.number("audio-pts") > 1.8 && audio.nativeClockStarts > initialClockStarts
        }

        #expect(audio.string("audio-out-params/format") == format)

        let clock = audio.number("audio-pts")
        try await audio.wait("continued compressed clock") { audio.number("audio-pts") > clock + 0.2 }

        #expect(audio.string("audio-out-params/format") == format)

        let postSeekClockStarts = audio.nativeClockStarts

        try audio.command(["seek", "5", "absolute+exact"])

        try await audio.wait("compressed output near EOF") {
            audio.number("audio-pts") > 5.1 && audio.nativeClockStarts > postSeekClockStarts
        }

        #expect(audio.string("audio-out-params/format") == format)
        try await audio.wait("compressed EOF") { audio.eof }

        #expect(audio.logs.contains("native compressed audio drained at"), "\(audio.logs)")
        #expect(!audio.logs.lowercased().contains("falling back to pcm"), "\(audio.logs)")
    }

    @Test(arguments: ["audio-ac3-5.1.mka", "audio-eac3-5.1.mka"])
    func `compressed bounded stream drains at natural EOF`(_ fixture: String) async throws {
        let audio = try Session(options: ["audio-spdif": "ac3,eac3"])
        defer { audio.close() }

        let format = fixture.contains("eac3") ? "spdif-eac3" : "spdif-ac3"

        try await audio.load(TestPaths.testMedia(fixture))

        try await audio.wait("bounded stream starts on Apple's clock") {
            audio.string("audio-out-params/format") == format && audio.nativeClockStarts > 0
                && audio.logs.contains("(bounded stream)")
        }

        let began = ContinuousClock.now

        try await audio.wait("bounded compressed stream reaches natural EOF", timeout: 35) {
            audio.eof
        }

        // The complete24-second stream must stay alive beyond queued input EOF.
        #expect(began.duration(to: .now) > .seconds(20))
        #expect(audio.logs.contains("native compressed audio drained at"), "\(audio.logs)")
        #expect(!audio.logs.lowercased().contains("falling back to pcm"), "\(audio.logs)")
    }

    @Test(arguments: [false, true])
    func `compressed close during startup is bounded`(paused: Bool) async throws {
        let audio = try Session(options: ["audio-spdif": "ac3,eac3", "gapless-audio": "yes"])
        defer { audio.close() }
        try await audio.load(TestPaths.testMedia("audio-ac3-stereo.mka"), resume: !paused)

        #expect(audio.string("audio-out-params/format") == "spdif-ac3")

        // Close synchronously just after initialization/resume, before yielding
        // the main run loop to Apple preroll. Even a parked clock must finish.
        let start = ContinuousClock.now

        audio.close()

        #expect(start.duration(to: .now) < .seconds(14))
    }

    @Test
    func `PCM starts once the renderer has enough`() async throws {
        let (audio, stream) = try heldPCM(at: 21.2)
        defer {
            stream.release()
            audio.close()
            withExtendedLifetime(stream) {}
        }
        try await audio.load(#require(URL(string: "testaudio://stream")))

        // The output's queue holds 2 s, and only 1.2 s have arrived.
        try await audio.wait("PCM plays what has arrived", timeout: 5) { audio.number("time-pos") > 20.5 }
        #expect(stream.isWaiting)

        stream.release()
        try await audio.wait("PCM goes on with new data", timeout: 5) { audio.number("time-pos") > 22 }
    }

    @Test
    func `PCM the renderer still holds plays on without an underrun`() async throws {
        let (audio, stream) = try heldPCM(at: 24)
        defer {
            stream.release()
            audio.close()
            withExtendedLifetime(stream) {}
        }
        try await audio.load(#require(URL(string: "testaudio://stream")))

        // The renderer keeps 2 s ahead, so it has asked for what comes after 24 s from about 22 s on.
        try await audio.wait("PCM plays from the renderer", timeout: 8) { audio.number("time-pos") > 22.8 }
        #expect(stream.isWaiting)
        stream.release()
        try await audio.wait("PCM goes on with new data", timeout: 5) { audio.number("time-pos") > 25 }
        audio.drainEvents()
        #expect(!audio.logs.contains("underrun"), "\(audio.logs)")
    }

    /// A new player item starts its clock 0.3-0.5 s after it is asked to, so the picture has to wait for it. Moving
    /// on and halting for it is what this guards against.
    @Test(arguments: [false, true])
    func `playback starts once passthrough can`(hasPicture: Bool) async throws {
        let audio = try Session(options: atmos(hasPicture: hasPicture))
        defer { audio.close() }

        for position in [0.0, 5] {
            audio.logs = ""
            if position == 0 {
                try await audio.load(atmosFile(hasPicture: hasPicture))
            } else {
                try audio.command(["seek", "\(position)", "absolute+exact"])
            }
            try await audio.wait("a restart at \(position) s") { audio.logs.contains("playback restart complete") }
            let halt = try await longestHalt(audio, from: position, until: position + 1.5)
            #expect(halt < .milliseconds(150))

            let lines = audio.logs.split(separator: "\n").map(String.init)
            let prepared = try #require(lines.firstIndex { $0.contains("passthrough preroll finished") }, "\(audio.logs)")
            let started = try #require(lines.firstIndex { $0.contains("playback restart complete") }, "\(audio.logs)")
            #expect(prepared < started)
            #expect(!audio.logs.contains(/did not engage|falling back/), "\(audio.logs)")
            try await expectSoundWithPicture(audio, from: position)
        }
    }

    /// A group gives all its devices one time to start at, however soon it is.
    @Test(arguments: [10, 500])
    func `passthrough starts at the host time it is given`(milliseconds: UInt64) async throws {
        let audio = try Session(options: atmos(hasPicture: false).merging(["audio-prepare-paused": "yes"]) { $1 })
        defer { audio.close() }
        try await audio.load(atmosFile(hasPicture: false), resume: false)
        try audio.command(["seek", "5", "absolute+exact"])
        try await audio.wait("the seek completes") {
            audio.logs.contains("passthrough preroll finished") && audio.string("seeking") == "no"
        }

        audio.logs = ""
        try audio.set("unpause-host-time", "\(DispatchTime.now().uptimeNanoseconds + milliseconds * 1_000_000)")
        try audio.set("pause", "no")
        try await audio.wait("the check of the start") { audio.logs.contains("host start check") }
        #expect(!audio.logs.contains("not used"), "\(audio.logs)")
        let scheduled = try #require(audio.logs.firstMatch(of: /host start \(passthrough.*\): ([0-9.]+) ms from now/))
        #expect(try #require(Double(scheduled.1)) <= Double(milliseconds))
        if milliseconds > 100 {
            try expectStartOnTime(audio)
        }
        try await audio.wait("the sound moves") { audio.number("audio-pts") > 6 }
    }

    #if os(macOS)
    /// A route change replaces the output just before a group starts.
    @Test(arguments: ["passthrough", "PCM"])
    func `an output opened before a start at a host time keeps that time`(output: String) async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        var options = try atmos(hasPicture: true).merging(screen.options) { $1 }
        options["audio-prepare-paused"] = "yes"
        if output == "PCM" {
            options["audio-spdif"] = ""
        }
        let audio = try Session(options: options)
        defer { audio.close() }
        try await audio.load(atmosFile(hasPicture: true), resume: false)
        try await audio.wait("the file is ready") { audio.logs.contains("playback restart complete") }
        audio.logs = ""
        try audio.command(["seek", "2", "absolute+exact"])
        try await audio.wait("the seek completes") {
            audio.logs.contains("playback restart complete") && audio.string("seeking") == "no"
        }

        audio.logs = ""
        let clock = ContinuousClock()
        let start = clock.now + .milliseconds(2500)
        try audio.set("unpause-host-time", "\(DispatchTime.now().uptimeNanoseconds + 2_500_000_000)")
        try audio.set("pause", "no")
        try await Task.sleep(for: .milliseconds(100))
        try audio.command(["ao-reload"])
        try await Task.sleep(for: .milliseconds(200))

        let position = 2.0
        while clock.now < start - .milliseconds(50) {
            audio.drainEvents()
            try #require(abs(audio.number("time-pos") - position) < 0.05, "\(audio.logs)")
            try await Task.sleep(for: .milliseconds(20))
        }
        try await audio.wait("the start") { audio.number("audio-pts") > position + 1 }
        let expected = position + (clock.now - start) / .seconds(1)
        #expect(abs(audio.number("audio-pts") - expected) < 0.1, "\(audio.logs)")
        #expect(abs(audio.number("time-pos") - expected) < 0.1, "\(audio.logs)")

        let last = try #require(audio.logs.range(of: "playback restart complete", options: .backwards), "\(audio.logs)")
        let after = audio.logs[last.upperBound...]
        #expect(!after.contains(/not used|missed|held up|started by itself|started again|falling back/), "\(audio.logs)")
        let offset = try #require(after.firstMatch(of: /host start check \(.*?\): ([+-][0-9.]+) ms off/), "\(audio.logs)")
        #expect(try abs(#require(Double(offset.1))) < 20)
    }

    /// A group pauses and starts again soon after someone changed the language.
    @Test
    func `a start at a host time soon after an audio change keeps that time`() async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let stream = try SyntheticCacheStream(contents: Data(contentsOf: TestPaths.multitrackMedia))
        let audio = try streamed(stream, options: screen.options.merging([
            "aid": "1",
            "audio-prepare-paused": "yes",
            "cache-secs": "60",
            "demuxer-cache-other-audio": "yes",
            "vid": "1",
        ]) { $1 })
        defer {
            stream.release()
            withExtendedLifetime(stream) { audio.close() }
        }
        try audio.command(["loadfile", "testaudio://media.mkv"])
        try audio.set("pause", "no")
        try await audio.wait("playback from the cache") {
            audio.number("audio-pts") > 1 && audio.node("demuxer-cache-state")?.mapValue?["idle"]?.boolValue == true
        }
        // Nothing can be read again.
        stream.hold(at: 0)

        try audio.set("aid", "2")
        try await Task.sleep(for: .milliseconds(300))
        try audio.set("pause", "yes")
        try await Task.sleep(for: .milliseconds(500))
        let position = audio.number("time-pos")
        audio.logs = ""
        let clock = ContinuousClock()
        let start = clock.now + .milliseconds(400)
        try audio.set("unpause-host-time", "\(DispatchTime.now().uptimeNanoseconds + 400_000_000)")
        try audio.set("pause", "no")
        try await audio.wait("the start") { audio.number("audio-pts") > position + 1 }
        let expected = position + (clock.now - start) / .seconds(1)
        #expect(abs(audio.number("time-pos") - expected) < 0.1, "\(audio.logs)")
        #expect(abs(audio.number("audio-pts") - expected) < 0.1, "\(audio.logs)")
        #expect(!audio.logs.contains("not used"), "\(audio.logs)")
    }

    /// The wait that is left isn't sound that is still to play.
    @Test(arguments: ["ao-reload", "seek 2 absolute+exact"])
    func `a pause before a start at a host time keeps the position`(change: String) async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        var options = try atmos(hasPicture: true).merging(screen.options) { $1 }
        options["audio-spdif"] = ""
        let audio = try Session(options: options)
        defer { audio.close() }
        try await audio.load(atmosFile(hasPicture: true), resume: false)
        try audio.command(["seek", "2", "absolute+exact"])
        try await audio.wait("the seek completes") {
            audio.logs.contains("playback restart complete") && audio.string("seeking") == "no" && audio.number("time-pos") > 1.9
        }

        try audio.set("unpause-host-time", "\(DispatchTime.now().uptimeNanoseconds + 2_500_000_000)")
        try audio.set("pause", "no")
        try await Task.sleep(for: .milliseconds(100))
        audio.logs = ""
        try audio.command(change.split(separator: " ").map(String.init))
        try await audio.wait("the output is ready again") { audio.logs.contains("playback restart complete") }
        try await Task.sleep(for: .milliseconds(200))
        try audio.set("pause", "yes")
        try await Task.sleep(for: .milliseconds(200))
        #expect(abs(audio.number("audio-pts") - 2) < 0.1, "\(audio.logs)")
    }
    #endif

    /// The start follows as soon as the seek completes, as in a group whose other devices were ready before.
    @Test(arguments: [10, 300, 500], [false, true])
    func `passthrough that is ready starts on time from a slow source`(
        milliseconds: UInt64,
        pausesDuringSeek: Bool
    ) async throws {
        // Two and a half times the 768 kbit/s of the audio.
        let stream = try SyntheticCacheStream(
            contents: Data(contentsOf: TestPaths.testMedia("audio-eac3-atmos-flag.mka")),
            deliveryBytesPerSecond: 240_000
        )
        let audio = try streamed(stream, options: atmos(hasPicture: false).merging(["audio-prepare-paused": "yes"]) { $1 })
        defer {
            stream.release()
            audio.close()
            withExtendedLifetime(stream) {}
        }
        try await audio.load(#require(URL(string: "testaudio://stream")), resume: pausesDuringSeek)
        if pausesDuringSeek {
            try await audio.wait("playback") { audio.number("time-pos") > 0.5 }
        }
        audio.logs = ""
        try audio.command(["seek", "14", "absolute+exact"])
        if pausesDuringSeek {
            try await audio.wait("the player prepares") { audio.logs.contains("passthrough preroll: preparing") }
            try audio.set("pause", "yes")
        }
        try await audio.wait("the seek completes") {
            audio.logs.contains("passthrough preroll finished") && audio.string("seeking") == "no"
        }

        try audio.set("unpause-host-time", "\(DispatchTime.now().uptimeNanoseconds + milliseconds * 1_000_000)")
        try audio.set("pause", "no")
        try await audio.wait("the sound moves") { audio.number("audio-pts") > 15 }
        try expectStartOnTime(audio)
    }

    /// The time limits on a preparation are for a player that is stuck, not for a slow source.
    @Test(arguments: [
        // 0.6 s of 768 kbit/s audio, less than the player needs to start.
        60000,
        // 1.4 s, enough to begin its preroll and too little to finish it.
        130_000
    ])
    func `passthrough waits for a slow source`(bytes: Int64) async throws {
        let stream = try SyntheticCacheStream(contents: Data(contentsOf: TestPaths.testMedia("audio-eac3-atmos-flag.mka")))
        stream.hold(at: bytes)
        let audio = try Session(options: ["audio-spdif": "eac3-joc", "cache": "yes", "cache-pause": "no"])
        defer {
            stream.release()
            audio.close()
            withExtendedLifetime(stream) {}
        }
        try audio.registerStream(
            protocol: "slowatmos",
            userData: Unmanaged.passUnretained(stream).toOpaque(),
            open: SyntheticCacheStream.open
        )
        try await audio.load(#require(URL(string: "slowatmos://audio")))
        try await audio.wait("the player prepares") { audio.logs.contains("passthrough preroll: preparing") }
        try await Task.sleep(for: .seconds(6))
        #expect(stream.isWaiting)

        stream.release()
        try await audio.wait("passthrough plays") { audio.number("audio-pts") > 2 }
        #expect(audio.string("audio-out-params/format") == "spdif-eac3")
    }

    /// The output holds the rest of the track soon after a restart near its end. The video is 2 s longer.
    @Test(arguments: [0.0, 5])
    func `the picture follows passthrough that plays its last seconds`(position: Double) async throws {
        let audio = try Session(options: atmos(hasPicture: true, audioLength: 10).merging(["start": "\(position)"]) { $1 })
        defer { audio.close() }
        try await audio.load(atmosFile(hasPicture: true))
        try await audio.wait("the output holds the rest") { audio.logs.contains("audio draining") }
        try await audio.wait("the sound moves") { audio.number("audio-pts") > position + 1.5 }
        var ahead: [Double] = []
        for _ in 0 ..< 40 {
            try await Task.sleep(for: .milliseconds(25))
            ahead.append(audio.number("time-pos") - audio.number("audio-pts"))
        }
        #expect(abs(ahead.sorted()[20]) < 0.05, "\(ahead)")

        let halt = try await longestHalt(audio, from: position + 2, until: 11.8)
        #expect(halt < .milliseconds(150))
    }

    /// An output that opens with much of a track still to read doesn't know its length, and AVPlayer's clock then stops short
    /// of the end.
    @Test
    func `the picture goes on where passthrough of an unknown length ends`() async throws {
        let part = try atmosFile(hasPicture: true).path
        let video = FileManager.default.temporaryDirectory.appending(path: "\(UUID()).edl")
        try "# mpv EDL v0\n\(part)\n\(part)\n".write(to: video, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: video) }
        let audio = try Session(options: atmos(hasPicture: true, audioLength: 18))
        defer { audio.close() }
        try await audio.load(video)
        let halt = try await longestHalt(audio, from: 12.5, until: 20)
        #expect(audio.logs.contains("bounded compressed EOF tail"), "\(audio.logs)")
        #expect(halt < .milliseconds(150))
    }

    /// There is nothing to prepare then, so nothing to wait for.
    @Test
    func `a seek past the end of passthrough audio completes`() async throws {
        let picture = try Session(options: atmos(hasPicture: true, audioLength: 5))
        defer { picture.close() }
        try await picture.load(atmosFile(hasPicture: true))
        try await picture.wait("playback") { picture.number("time-pos") > 0.5 }
        try picture.command(["seek", "8", "absolute+exact"])
        try await picture.wait("the picture goes on") { picture.number("time-pos") > 8.5 }

        let audio = try Session(options: atmos(hasPicture: false))
        defer { audio.close() }
        try await audio.load(atmosFile(hasPicture: false))
        try await audio.wait("playback") { audio.number("time-pos") > 0.5 }
        try audio.command(["seek", "100", "absolute-percent+exact"])
        try await audio.wait("the file ends") { audio.eof }
    }

    /// A stall in which the audio runs dry: "playing" without sound lets the picture run ahead of it.
    @Test
    func `sound returns as soon as buffering after a stall ends`() async throws {
        // Delivered at one and a half times the playback speed: a full output queue takes over a second.
        let stream = SyntheticCacheStream(length: 192_000 * 60, deliveryBytesPerSecond: 192_000 * 1.5)
        stream.hold(at: 192_000 * 4)
        let audio = try streamed(stream, options: ["cache-pause-wait": "1"], isRaw: true)
        defer {
            stream.release()
            audio.close()
            withExtendedLifetime(stream) {}
        }
        try await audio.load(#require(URL(string: "testaudio://stream")))
        try await audio.wait("audio runs dry") { audio.string("paused-for-cache") == "yes" && audio.number("time-pos") > 3 }
        #expect(stream.isWaiting)
        try await Task.sleep(for: .milliseconds(500))
        let stopped = audio.number("time-pos")

        stream.release()
        try await audio.wait("buffering ends") { audio.string("paused-for-cache") == "no" }
        try await Task.sleep(for: .milliseconds(200))
        #expect(audio.number("time-pos") > stopped + 0.1)
        try await audio.wait("audio goes on") { audio.number("time-pos") > stopped + 1.5 }
        #expect(audio.string("paused-for-cache") == "no")
    }

    /// The renderer holds audio before a start, with the volume already in the samples.
    @Test(arguments: [false, true])
    func `mute while paused applies to all that plays next`(mutes: Bool) async throws {
        let tap = AudioRendererTap()
        defer { tap.remove() }
        // Gapless audio ends the file once all of it is queued.
        let audio = try Session(options: ["gapless-audio": "no", "mute": mutes ? "no" : "yes", "volume": "100"])
        defer { audio.close() }
        try await audio.load(TestPaths.testMedia("audio-pcm-stereo.mka"), resume: false)
        try audio.command(["seek", "2", "absolute+exact"])
        try await audio.wait("the paused seek completes") { abs(audio.number("time-pos") - 2) < 0.05 && audio.string("seeking") == "no" }
        try await Task.sleep(for: .milliseconds(300))
        #expect((mutes ? tap.queued.silent : tap.queued.audible) == 0)
        #expect((mutes ? tap.queued.audible : tap.queued.silent) > 0)

        try audio.set("mute", mutes ? "yes" : "no")
        try audio.set("pause", "no")
        try await audio.wait("audio plays") { audio.number("audio-pts") > 2.5 }
        #expect((mutes ? tap.queued.audible : tap.queued.silent) == 0)
        #expect((mutes ? tap.queued.silent : tap.queued.audible) > 0.5)
        // Nothing is left out or repeated.
        let rest = audio.number("duration") - 2
        let flushes = tap.flushes.count
        try await audio.wait("the output closes") { tap.flushes.count > flushes }
        #expect(abs(tap.flushes[flushes].seconds - rest) < 0.05)
    }

    /// The output has read the end long before it is heard, up to 2 s for the longer ones.
    @Test(arguments: [0.5, 1.6, 5])
    func `the end of a file plays out after a paused seek`(beforeEnd: Double) async throws {
        let tap = AudioRendererTap()
        defer { tap.remove() }
        let audio = try Session()
        defer { audio.close() }
        try await audio.load(TestPaths.testMedia("audio-pcm-stereo.mka"), resume: false)
        let rest = try await pausedSeek(audio, beforeEnd: beforeEnd)
        try await Task.sleep(for: .milliseconds(300))

        let flushes = tap.flushes.count
        let start = ContinuousClock.now
        try audio.set("pause", "no")
        try await audio.wait("the output closes", timeout: 10) { tap.flushes.count > flushes }
        #expect(start.duration(to: tap.flushes[flushes].time) > .seconds(rest - 0.05))
        #expect(abs(tap.flushes[flushes].seconds - rest) < 0.05)
        #expect(!audio.logs.contains("drain timeout"))
    }

    /// Gapless items share the output, which holds the end of one when the next is ready.
    @Test(arguments: [1.6, 3])
    func `an item plays out before the next one`(beforeEnd: Double) async throws {
        let tap = AudioRendererTap()
        defer { tap.remove() }
        let audio = try Session()
        defer { audio.close() }
        let media = try TestPaths.testMedia("audio-pcm-stereo.mka")
        try await audio.load(media, resume: false)
        let duration = audio.number("duration")
        let rest = try await pausedSeek(audio, beforeEnd: beforeEnd)
        try audio.command(["loadfile", media.path, "append"])
        try await Task.sleep(for: .milliseconds(300))

        let flushes = tap.flushes.count
        let start = ContinuousClock.now
        try audio.set("pause", "no")
        try await audio.wait("the output closes", timeout: 15) { tap.flushes.count > flushes }
        #expect(start.duration(to: tap.flushes[flushes].time) > .seconds(rest + duration - 0.05))
        #expect(abs(tap.flushes[flushes].seconds - rest - duration) < 0.05)
    }

    /// Everything is queued by then, and the file stays open as it does while its video goes on.
    @Test
    func `a pause while the end plays takes effect at once and keeps the rest`() async throws {
        let tap = AudioRendererTap()
        defer { tap.remove() }
        let audio = try Session(options: ["keep-open": "yes", "keep-open-pause": "no"])
        defer { audio.close() }
        try await audio.load(TestPaths.testMedia("audio-pcm-stereo.mka"), resume: false)
        let rest = try await pausedSeek(audio, beforeEnd: 3)
        try await Task.sleep(for: .milliseconds(300))

        let flushes = tap.flushes.count
        var start = ContinuousClock.now
        try audio.set("pause", "no")
        try await audio.wait("the file ends") { audio.string("eof-reached") == "yes" }
        try await Task.sleep(until: start + .milliseconds(500), clock: .continuous)
        let pause = ContinuousClock.now
        try audio.set("pause", "yes")
        #expect(pause.duration(to: .now) < .milliseconds(300))
        let played = start.duration(to: .now)
        try await Task.sleep(for: .seconds(1))

        start = .now
        try audio.set("pause", "no")
        // Now the file may end, which closes the output once it has played out.
        try audio.set("keep-open", "no")
        try await audio.wait("the output closes", timeout: 10) { tap.flushes.count > flushes }
        #expect(played + start.duration(to: tap.flushes[flushes].time) > .seconds(rest - 0.05))
    }

    /// The file stays open, so that nothing but the end of the audio can stop the output.
    @Test
    func `the output plays all it holds when the audio ends`() async throws {
        let tap = AudioRendererTap()
        defer { tap.remove() }
        let audio = try Session(options: ["gapless-audio": "no", "keep-open": "yes", "keep-open-pause": "no"])
        defer { audio.close() }
        try await audio.load(TestPaths.testMedia("audio-pcm-stereo.mka"), resume: false)
        let rest = try await pausedSeek(audio, beforeEnd: 3)

        let flushes = tap.flushes.count
        let start = ContinuousClock.now
        try audio.set("pause", "no")
        try await audio.wait("the file ends") { audio.string("eof-reached") == "yes" }
        try await Task.sleep(until: start + .seconds(rest + 0.2), clock: .continuous)
        #expect(tap.flushes.dropFirst(flushes).allSatisfy { start.duration(to: $0.time) > .seconds($0.seconds - 0.05) })
    }

    /// The next item's data stops before the output's queue is full. It comes at once, after the last item
    /// has played out, or while the output plays the end of it.
    @Test(arguments: [(0.5, 0), (0.5, 1), (3, 1.5)])
    func `the next item starts once the renderer has enough`(rest: Double, delay: Double) async throws {
        let tap = AudioRendererTap()
        defer { tap.remove() }
        let stream = SyntheticCacheStream(length: 192_000 * 60)
        stream.hold(at: delay == 0 ? 192_000 * 6 / 5 : 0)
        let audio = try streamed(stream, options: ["cache-pause": "no"])
        defer {
            stream.release()
            audio.close()
            withExtendedLifetime(stream) {}
        }
        try await audio.load(TestPaths.testMedia("audio-pcm-stereo.mka"), resume: false)
        _ = try await pausedSeek(audio, beforeEnd: rest)
        try audio.command([
            "loadfile",
            "testaudio://stream",
            "append",
            "-1",
            "demuxer=rawaudio,demuxer-rawaudio-format=s16le,demuxer-rawaudio-rate=48000,demuxer-rawaudio-channels=stereo",
        ])
        try await Task.sleep(for: .milliseconds(300))

        let flushes = tap.flushes.count
        let start = ContinuousClock.now
        try audio.set("pause", "no")
        try await audio.wait("the next item opens") { audio.string("path") == "testaudio://stream" && stream.isWaiting }
        try await Task.sleep(for: .seconds(delay))
        stream.hold(at: 192_000 * 6 / 5)
        try await audio.wait("the next item plays", timeout: 5) { (0.5 ... 1.5).contains(audio.number("time-pos")) }
        #expect(stream.isWaiting)
        // Only what has been heard is dropped.
        #expect(tap.flushes.dropFirst(flushes).allSatisfy { start.duration(to: $0.time) > .seconds($0.seconds - 0.05) })
    }

    /// A failed renderer takes no more data and never recovers, and its clock runs on.
    @Test
    func `a renderer that fails while playing is replaced`() async throws {
        let failures = FailingAudioRenderers()
        defer { failures.remove() }
        let audio = try Session(options: ["ao": "avfoundation,", "gapless-audio": "no"])
        defer { audio.close() }
        try await audio.load(TestPaths.testMedia("audio-pcm-stereo.mka"))
        try await audio.wait("PCM plays") { audio.number("audio-pts") > 1.5 }

        failures.failNext(1)
        try await audio.wait("a new renderer takes over") { audio.logs.contains("audio renderer failed") }
        let position = audio.number("time-pos")
        #expect(position < 3, "The failure waits for the renderer's next request")
        try await audio.wait("PCM goes on") { audio.number("audio-pts") > position + 1 }
        #expect(audio.number("audio-pts") < position + 1.5)
        #expect(audio.string("current-ao") == "avfoundation")
        #expect(failures.count == 1)
    }

    /// Another format waits until the old output has played what it holds, which a failed one never does.
    @Test(arguments: [false, true])
    func `a renderer that fails before another format is replaced`(isNextFile: Bool) async throws {
        let failures = FailingAudioRenderers()
        defer { failures.remove() }
        let audio = try Session(options: isNextFile ? ["gapless-audio": "weak"] : stereoThenSurround())
        defer { audio.close() }
        if isNextFile {
            try await audio.load(TestPaths.testMedia("audio-pcm-stereo.mka"), resume: false)
            _ = try await pausedSeek(audio, beforeEnd: 2.3)
            try audio.command(["loadfile", TestPaths.testMedia("audio-pcm-5.1.mka").path, "append"])
        } else {
            try await audio.load(TestPaths.testMedia("video-h264-long-gop.mp4"), resume: false)
            try audio.command(["seek", "1.7", "absolute+exact"])
        }
        try await Task.sleep(for: .seconds(1))
        failures.failNext(1)
        try audio.set("pause", "no")

        try await audio.wait("the other format plays") {
            audio.string("audio-out-params/channel-count") == "6" && audio.number("audio-pts") > (isNextFile ? 1 : 5)
        }
        #expect(failures.count == 1)
        #expect(audio.logs.contains("audio renderer failed"))
        #expect(!audio.logs.contains("The old audio output doesn't finish."), "Replaced at once, not when the time is up")
    }

    @Test
    func `the next audio output opens when a second renderer fails to start`() async throws {
        let failures = FailingAudioRenderers()
        defer { failures.remove() }
        failures.failNext(.max)
        let audio = try Session(options: ["ao": "avfoundation,"])
        defer { audio.close() }
        try audio.set("pause", "no")
        try audio.command(["loadfile", TestPaths.testMedia("audio-pcm-stereo.mka").path])

        try await audio.wait("another output plays") {
            !["", "avfoundation"].contains(audio.string("current-ao")) && audio.number("audio-pts") > 1
        }
        #expect(failures.count == 2)
    }

    /// The output's check about 100 ms after the host time also tells a start it had to wait for or
    /// make again, which the clock's position alone doesn't show.
    @Test(arguments: ["audio-ac3-5.1.mka", "audio-dts-multitrack.mkv"])
    func `repeated starts at a host time begin on time`(media: String) async throws {
        let audio = try Session(options: ["audio-spdif": "ac3,eac3"])
        defer { audio.close() }
        try await audio.load(TestPaths.testMedia(media))
        try await audio.wait("audio plays") { audio.number("audio-pts") > 1 }
        let isPCM = !audio.string("audio-out-params/format").contains("spdif")

        for start in 1 ... 8 {
            try audio.set("pause", "yes")
            try await audio.wait("pause \(start) takes effect") { audio.string("core-idle") == "yes" }
            try await Task.sleep(for: .milliseconds(300))
            audio.drainEvents()
            audio.logs = ""

            try audio.set("unpause-host-time", String(DispatchTime.now().uptimeNanoseconds + 200_000_000))
            try audio.set("pause", "no")
            try await audio.wait("the check of start \(start)", timeout: 3) { audio.logs.contains("host start check") }
            // A late start is waited for and restarted after its check.
            try await Task.sleep(for: .seconds(1))
            audio.drainEvents()

            let checks = audio.logs.split(separator: "\n").filter { $0.contains("host start") }
            #expect(!audio.logs.contains(/missed|held up|started by itself|started again|still not started/), "\(checks)")
            let offset = try #require(audio.logs.firstMatch(of: /host start check \(.*\): ([+-][0-9.]+) ms off/), "\(checks)")
            #expect(try abs(#require(Double(offset.1))) < 20, "\(checks)")
            if isPCM {
                let queued = try #require(audio.logs.firstMatch(of: /host start check \(PCM\): ([0-9.-]+) ms queued/), "\(checks)")
                #expect(try #require(Double(queued.1)) > 200, "\(checks)")
            }
        }
    }

    @Test(arguments: [256, 768], MPVAudioConfiguration.DolbyDecoding.allCases)
    func `EAC3 bitrate supports playback and PCM processing`(bitrate: Int, policy: MPVAudioConfiguration.DolbyDecoding) async throws {
        let audio = try Session(options: MPVAudioConfiguration(dolbyDecoding: policy).mpvOptions)
        defer { audio.close() }
        try await audio.load(TestPaths.testMedia("audio-eac3-\(bitrate)k-5.1.mka"))
        try await audio.wait("\(bitrate)k EAC3 advances") { audio.number("audio-pts") > 0.5 }
        #expect(audio.number("current-tracks/audio/demux-channel-count") == 6)
        let position = audio.number("audio-pts")
        if policy == .automatic {
            try audio.set("speed", "1.25")
        }
        try await audio.wait("PCM playback continues") {
            audio.node("avfoundation-audio-spatialization")?.mapValue?["path"] == .string("sample-buffer")
                && audio.number("audio-pts") > position + 0.2
        }
    }

    #if os(macOS)
    @Test
    func `explicit device uses PCM without affecting another compressed player`() async throws {
        let compressed = try Session(
            options: [
                "audio-spdif": "ac3,eac3",
                "loop-file": "inf",
            ]
        )
        defer {
            compressed.close()
        }

        let devices = compressed.node("audio-device-list")

        guard case let .array(entries) = devices else {
            Issue.record("Audio device list unavailable")

            return
        }

        let names = entries.compactMap { entry -> String? in
            guard case let .map(values) = entry,
                  case let .string(name) = values["name"],
                  name.hasPrefix("avfoundation/"),
                  name != "avfoundation/"
            else {
                return nil
            }

            return name
        }

        let device = try #require(names.first, "This test needs an explicit AVFoundation output device.")
        let routed = try Session(options: ["audio-spdif": "ac3,eac3", "audio-device": device])
        defer {
            routed.close()
        }

        try await compressed.load(TestPaths.testMedia("audio-ac3-stereo.mka"))

        try await compressed.wait("first compressed player clock") {
            compressed.string("audio-out-params/format") == "spdif-ac3"
                && compressed.number("audio-pts") > 0.2
                && compressed.nativeClockStarts > 0
        }

        try await routed.load(TestPaths.testMedia("audio-eac3-stereo.mka"))

        try await routed.wait("explicit device PCM routing") {
            routed.string("current-ao") == "avfoundation" && routed.number("audio-pts") > 0.2
        }

        #expect(!routed.string("audio-out-params/format").contains("spdif"))
        #expect(routed.string("audio-device") == device)

        try await compressed.wait("independent compressed player") {
            compressed.string("audio-out-params/format") == "spdif-ac3"
                && compressed.number("audio-pts") > 0.2
        }

        try await compressed.wait("compressed output reopens across the first loop boundary") {
            compressed.nativeClockStarts >= 2
                && compressed.string("audio-out-params/format") == "spdif-ac3"
                && compressed.number("audio-pts") > 0.2
        }

        let clock = compressed.number("audio-pts")

        try await compressed.wait("concurrent compressed clock continues") {
            let now = compressed.number("audio-pts")
            return now > clock + 0.2 || (clock > 5 && now < clock - 1)
        }

        #expect(compressed.string("audio-out-params/format") == "spdif-ac3")
        #expect(!compressed.logs.lowercased().contains("falling back to pcm"), "\(compressed.logs)")
    }
    #endif

    /// Another format needs another output, which opens once the old one has played what it holds. Until then mpv goes
    /// on, or the picture halts and a pause comes late.
    @Test(arguments: [nil, 1, 2, 2.6, 3.5])
    func `the old audio format plays out while playback goes on`(beforeChange: Double?) async throws {
        let tap = AudioRendererTap()
        defer { tap.remove() }
        let audio = try Session(options: stereoThenSurround())
        defer { audio.close() }
        try await audio.load(TestPaths.testMedia("video-h264-long-gop.mp4"), resume: false)
        if let beforeChange {
            try audio.command(["seek", "\(4 - beforeChange)", "absolute+exact"])
        }
        try await Task.sleep(for: .seconds(1))
        try await audio.wait("the seek completes") { audio.string("seeking") == "no" }

        let flushes = tap.flushes.count
        let start = audio.number("time-pos")
        let unpause = ContinuousClock.now
        try audio.set("pause", "no")
        let halt = try await longestHalt(audio, from: start, until: 6)
        #expect(halt < .milliseconds(400))
        #expect(audio.string("audio-out-params/channel-count") == "6")
        #expect(audio.number("audio-pts") > 5)
        let closed = try #require(tap.flushes.dropFirst(flushes).first)
        #expect(abs(closed.seconds - (beforeChange ?? 4)) < 0.05)
        #expect(unpause.duration(to: closed.time) > .seconds((beforeChange ?? 4) - 0.05))
    }

    /// A failed output never runs dry. All that is left of the old format fits into mpv's queue here, or mpv wouldn't get
    /// to the other one.
    @Test(arguments: [false, true])
    func `an output that takes no more audio doesn't hold up another format`(isNextFile: Bool) async throws {
        let tap = AudioRendererTap()
        defer { tap.remove() }
        let audio = try Session(options: isNextFile ? ["gapless-audio": "weak"] : stereoThenSurround())
        defer { audio.close() }
        if isNextFile {
            try await audio.load(TestPaths.testMedia("audio-pcm-stereo.mka"), resume: false)
            _ = try await pausedSeek(audio, beforeEnd: 2.3)
            try audio.command(["loadfile", TestPaths.testMedia("audio-pcm-5.1.mka").path, "append"])
        } else {
            try await audio.load(TestPaths.testMedia("video-h264-long-gop.mp4"), resume: false)
            try audio.command(["seek", "1.7", "absolute+exact"])
        }
        try await Task.sleep(for: .seconds(1))
        tap.stall()
        try audio.set("pause", "no")

        try await audio.wait("the other format plays", timeout: 12) {
            audio.string("audio-out-params/channel-count") == "6" && audio.number("audio-pts") > (isNextFile ? 1 : 5)
        }
        #expect(audio.logs.contains("The old audio output doesn't finish."))
    }

    /// Also when the output has failed and never gets to the end.
    @Test(arguments: [false, true])
    func `commands are taken while the end of an audio file plays out`(isStalled: Bool) async throws {
        let tap = AudioRendererTap()
        defer { tap.remove() }
        let audio = try Session()
        defer { audio.close() }
        try await audio.load(TestPaths.testMedia("audio-pcm-stereo.mka"), resume: false)
        _ = try await pausedSeek(audio, beforeEnd: 2.3)
        try await Task.sleep(for: .seconds(1))
        if isStalled {
            tap.stall()
        }
        try audio.set("pause", "no")

        let clock = ContinuousClock()
        let start = clock.now
        var longest = Duration.zero
        while clock.now < start + .seconds(3) {
            let call = clock.now
            _ = audio.string("mpv-version")
            longest = max(longest, clock.now - call)
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(longest < .milliseconds(300))
    }

    /// The clock moves whether or not anything is heard, so a renderer that got past its start proves little.
    @Test
    func `the next audio output opens when a second renderer fails soon after the first`() async throws {
        let failures = FailingAudioRenderers()
        defer { failures.remove() }
        let audio = try Session(options: ["ao": "avfoundation,", "gapless-audio": "no"])
        defer { audio.close() }
        try await audio.load(TestPaths.testMedia("audio-pcm-stereo.mka"))

        for position in [1.5, 3] {
            try await audio.wait("PCM plays to \(position) s") { audio.number("audio-pts") > position }
            #expect(audio.string("current-ao") == "avfoundation")
            let failed = failures.count
            failures.failNext(1)
            try await audio.wait("a renderer fails") { failures.count > failed }
        }
        try await audio.wait("another output plays") {
            !["", "avfoundation"].contains(audio.string("current-ao")) && audio.number("audio-pts") > 4.5
        }
    }

    @Test
    func `failures far apart don't give up the audio output`() async throws {
        let failures = FailingAudioRenderers()
        defer { failures.remove() }
        failures.failNext(1)
        let stream = SyntheticCacheStream(length: 192_000 * 60)
        let audio = try streamed(stream, options: ["ao": "avfoundation,"], isRaw: true)
        defer {
            audio.close()
            withExtendedLifetime(stream) {}
        }
        try await audio.load(#require(URL(string: "testaudio://stream")))
        try await audio.wait("the second renderer lasts") { audio.number("audio-pts") > 10.5 }
        #expect(failures.count == 1)

        // The one after it fails at its start, like the first.
        failures.failNext(1)
        let position = audio.number("audio-pts")
        try audio.command(["ao-reload"])
        try await audio.wait("a renderer fails") { failures.count == 2 }
        try await audio.wait("audio goes on") { audio.number("audio-pts") > position + 1 }
        #expect(audio.string("current-ao") == "avfoundation")
    }

    /// The reload repeats the seek to go on from the same place, but only the seek's target is the same.
    @Test
    func `a reload during a relative seek keeps its target`() async throws {
        // Some audio after the target, too little to start: the seek stays unfinished.
        let stream = SyntheticCacheStream(length: 192_000 * 60)
        stream.hold(at: 192_000 * 104 / 10)
        let audio = try streamed(stream, options: ["cache-pause": "no"], isRaw: true)
        defer {
            stream.release()
            audio.close()
            withExtendedLifetime(stream) {}
        }
        try await audio.load(#require(URL(string: "testaudio://stream")), resume: false)
        try await audio.wait("the stream is read") { stream.isWaiting && audio.string("seeking") == "no" }
        try audio.command(["seek", "10", "relative+exact"])
        try await Task.sleep(for: .milliseconds(300))
        #expect(audio.string("seeking") == "yes")

        audio.drainEvents()
        audio.logs = ""
        try audio.command(["ao-reload"])
        try await audio.wait("the seek is repeated") { audio.logs.contains("hr-seek, skipping to") }
        stream.release()
        try await audio.wait("the seek completes") { audio.string("seeking") == "no" }
        #expect(abs(audio.number("time-pos") - 10) < 0.05)
    }

    #if os(macOS)
    /// A start gets a time so that its first frames show, and passthrough keeps one only with enough data.
    @Test
    func `the picture starts with passthrough from a slow source`() async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        let stream = try SyntheticCacheStream(
            contents: Data(contentsOf: TestPaths.testMedia("audio-eac3-atmos-flag.mka")),
            deliveryBytesPerSecond: 240_000
        )
        let options = try screen.options.merging(atmos(hasPicture: true)) { _, new in new }
            .merging(["audio-files": "testaudio\\://stream", "cache-pause": "no"]) { _, new in new }
        let audio = try streamed(stream, options: options)
        defer {
            stream.release()
            audio.close()
            withExtendedLifetime(stream) {}
        }
        try await audio.load(atmosFile(hasPicture: true))
        try await audio.wait("playback") { audio.number("audio-pts") > 0.5 }

        audio.logs = ""
        try audio.command(["seek", "8", "absolute+exact"])
        try await expectSoundWithPicture(audio, from: 8)
        #expect(!audio.logs.contains(/missed|started again|falling back/), "\(audio.logs)")
    }

    /// The frames that wait in the renderer need less time than the player that passthrough starts.
    @Test(arguments: [true, false])
    func `a resume leaves passthrough the time of any other start`(isPassthrough: Bool) async throws {
        let screen = HostPresentationScreen()
        defer { screen.close() }
        var options = try atmos(hasPicture: true).merging(screen.options) { $1 }
        if !isPassthrough {
            options["audio-spdif"] = ""
        }
        let audio = try Session(options: options)
        defer { audio.close() }
        try await audio.load(atmosFile(hasPicture: true))
        try await audio.wait("playback") { audio.number("audio-pts") > 1 }

        try audio.set("pause", "yes")
        try await Task.sleep(for: .milliseconds(500))
        audio.drainEvents()
        audio.logs = ""
        let position = audio.number("time-pos")
        try audio.set("pause", "no")
        try await audio.wait("playback goes on") { audio.number("time-pos") > position + 0.5 }

        let delay = try #require(audio.logs.firstMatch(of: /starting in ([0-9.]+) ms/), "\(audio.logs)")
        let expected = isPassthrough ? 205.0 ..< 212 : 80 ..< 100
        #expect(try expected.contains(#require(Double(delay.1))), "\(delay.0)")
        #expect(!audio.logs.contains(/missed|started again|falling back/), "\(audio.logs)")
    }
    #endif

    /// Audio that changes its format at 4 s, for beside a video.
    private func stereoThenSurround() throws -> [String: String] {
        let parts = try [("audio-pcm-stereo.mka", 4), ("audio-pcm-5.1.mka", 6)].map { name, length in
            let path = try TestPaths.testMedia(name).path
            return "%\(path.utf8.count)%\(path),0,\(length)"
        }
        return ["gapless-audio": "weak", "vid": "auto", "audio-files": "edl\\://" + parts.joined(separator: ";")]
    }

    /// How long the position stands still from its first movement until it gets to the end.
    private func longestHalt(_ audio: Session, from start: Double, until end: Double) async throws -> Duration {
        try await audio.wait("the position moves") { audio.number("time-pos") > start + 0.05 }
        let clock = ContinuousClock()
        var last = (position: audio.number("time-pos"), since: clock.now)
        let limit = clock.now + .seconds(end - start + 8)
        var halt = Duration.zero
        while last.position < end, clock.now < limit {
            try await Task.sleep(for: .milliseconds(5))
            audio.drainEvents()
            let position = audio.number("time-pos")
            halt = max(halt, clock.now - last.since)
            if position != last.position {
                last = (position, clock.now)
            }
        }
        return halt
    }

    private func checkPublicConfiguration(
        _ fixture: String,
        decoding: MPVAudioConfiguration.DolbyDecoding,
        spatialization: MPVAudioConfiguration.Spatialization,
        isCompressed: Bool
    ) async throws {
        let player = MPVPlayer(configuration: .init(
            audio: .init(dolbyDecoding: decoding, spatialization: spatialization),
            automaticallyPlays: false,
            logLevel: .verbose,
            volume: 0
        ))
        defer { player.stop() }
        player.setDiagnosticsEnabled(true)

        #expect(!player.hasActiveRenderSurface)

        var sinkMuted = false
        var logs: [String] = []
        var completed = false

        player.logHandler = { message in
            logs.append("[\(message.prefix)] \(message.message)")

            if message.message.contains("AUDIO_AUDIT_MUTED=yes") {
                sinkMuted = true
            }
        }

        defer {
            if !completed {
                print(
                    """
                    Public audio audit: state=\(player.state) position=\(player.position) \
                    error=\(String(describing: player.lastError)) audio=\(player.playbackDiagnostics.audio)
                    """
                )

                print(logs.suffix(100).joined(separator: "\n"))
            }
        }

        player.setMuted(true)
        try player.load(TestPaths.testMedia(fixture))

        try await eventually("public player native audio initialized") {
            player.playbackDiagnostics.audio.output == "avfoundation"
                && player.playbackDiagnostics.audio.nativePath != nil
        }

        // Mute the actual sink before starting compressed audio, then verify
        // the public command reached it without changing video backends.
        player.setProperty("ao-mute", to: "yes")
        player.executeCommand("expand-properties", arguments: ["print-text", "AUDIO_AUDIT_MUTED=${ao-mute}"])
        try await eventually("native sink muted") { sinkMuted }
        player.play()

        try await eventually("public audio playback and spatialization observations") {
            player.position.seconds > 0.2
                && player.playbackDiagnostics.audio.allowsStereoSpatialization != nil
                && player.playbackDiagnostics.audio.allowsMultichannelSpatialization != nil
        }

        let audio = player.playbackDiagnostics.audio

        #expect(audio.nativePath == (isCompressed ? "avplayer" : "sample-buffer"))
        #expect(audio.outputFormat?.contains("spdif") == isCompressed)
        #expect(audio.sourceChannels?.contains("5.1") == true)
        #expect(audio.allowsStereoSpatialization == (spatialization == .automatic))
        #expect(audio.allowsMultichannelSpatialization == (spatialization != .disabled))

        let firstPosition = player.position

        try await eventually("public audio clock continues after input drains") {
            player.position > firstPosition + .milliseconds(400)
        }

        player.pause()
        try await eventually("public audio paused") { player.state == .paused && player.isPaused }

        let seekPosition = player.position + .seconds(1)

        player.seek(by: .seconds(1))

        try await eventually("relative audio seek uses the current native clock") {
            player.state == .paused && abs(player.position.seconds - seekPosition.seconds) < 0.2
        }

        player.setPlaybackRate(1.25)
        player.play()

        try await eventually("public rate request uses PCM") {
            player.playbackDiagnostics.audio.nativePath == "sample-buffer"
                && player.playbackDiagnostics.audio.outputFormat?.contains("spdif") == false
        }

        #expect(player.videoOutput == .sampleBuffer)
        #expect(player.lastError == nil)
        #expect(player.playbackDiagnostics.audio.allowsStereoSpatialization == (spatialization == .automatic))
        #expect(player.playbackDiagnostics.audio.allowsMultichannelSpatialization == (spatialization != .disabled))
        #expect(player.lastError == nil)
        completed = true
    }

    /// Raw audio at 192,000 bytes per second whose data stops at a position until the stream is released.
    private func heldPCM(at seconds: Double) throws -> (Session, SyntheticCacheStream) {
        let stream = SyntheticCacheStream(length: 192_000 * 60)
        stream.hold(at: Int64(seconds * 10) * 19200)
        return try (streamed(stream, options: ["cache-pause": "no", "start": "20"], isRaw: true), stream)
    }

    /// Returns the exact time left.
    private func pausedSeek(_ audio: Session, beforeEnd rest: Double) async throws -> Double {
        let target = audio.number("duration") - rest
        try audio.command(["seek", String(target), "absolute+exact"])
        try await audio.wait("the paused seek completes") {
            abs(audio.number("time-pos") - target) < 0.05 && audio.string("seeking") == "no"
        }
        return audio.number("duration") - audio.number("time-pos")
    }

    /// Audio that carries the Atmos flag, on its own or beside a video.
    private func atmos(hasPicture: Bool, audioLength: Int? = nil) throws -> [String: String] {
        guard hasPicture else { return ["audio-spdif": "eac3-joc"] }

        let path = try TestPaths.testMedia("audio-eac3-atmos-flag.mka").path
        return [
            "audio-spdif": "eac3-joc",
            "vid": "auto",
            "audio-files": audioLength.map { "edl\\://%\(path.utf8.count)%\(path),0,\($0)" } ?? path
        ]
    }

    private func atmosFile(hasPicture: Bool) throws -> URL {
        try TestPaths.testMedia(hasPicture ? "video-h264-long-gop.mp4" : "audio-eac3-atmos-flag.mka")
    }

    private func expectStartOnTime(_ audio: Session) throws {
        #expect(!audio.logs.contains(/missed|held up|started by itself|started again|falling back/), "\(audio.logs)")
        let check = /host start check \(passthrough.*\): ([+-][0-9.]+) ms off/
        let offset = try #require(audio.logs.firstMatch(of: check), "\(audio.logs)")
        #expect(try abs(#require(Double(offset.1))) < 20)
    }

    private func expectSoundWithPicture(_ audio: Session, from position: Double) async throws {
        try await audio.wait("the sound moves") { audio.number("audio-pts") > position + 1.5 }
        #expect(abs(audio.number("time-pos") - audio.number("audio-pts")) < 0.1)
    }

    /// A session that plays the stream as `testaudio://`.
    private func streamed(_ stream: SyntheticCacheStream, options: [String: String], isRaw: Bool = false) throws -> Session {
        var all = ["ao-avfoundation-max-lookahead": "2", "cache": "yes"]
        if isRaw {
            all["demuxer"] = "rawaudio"
            all["demuxer-rawaudio-channels"] = "stereo"
            all["demuxer-rawaudio-format"] = "s16le"
            all["demuxer-rawaudio-rate"] = "48000"
        }
        let audio = try Session(options: all.merging(options) { _, new in new })
        try audio.registerStream(
            protocol: "testaudio",
            userData: Unmanaged.passUnretained(stream).toOpaque(),
            open: SyntheticCacheStream.open
        )
        return audio
    }
}
#endif

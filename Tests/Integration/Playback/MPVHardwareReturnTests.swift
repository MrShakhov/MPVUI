#if os(macOS)
import Foundation
import Libmpv
@testable import MPVCore
@testable import MPVUI
import Testing
import VideoToolbox

/// iOS takes the decoder's session from an app in the background. The test file has sound and keyframes at 0 and 10 seconds.
@Suite(
    .tags(.integration),
    .serialized,
    .timeLimit(.minutes(1)),
    .enabled(if: VTIsHardwareDecodeSupported(kCMVideoCodecType_H264), "Requires a hardware H.264 decoder.")
)
@MainActor
struct MPVHardwareReturnTests {

    @Test(arguments: [MPVPlayerConfiguration.VideoOutput.sampleBuffer, .metal], [true, false])
    func `a film paused in the background plays on in hardware`(output: MPVPlayerConfiguration.VideoOutput, waits: Bool) async throws {
        let film = try await Film(output: output)
        defer { film.close() }
        let paused = film.position
        let seeks = film.seeks
        var reportsSeek = false
        let events = film.player.makeEventStream()
        let listener = Task {
            for await event in events {
                if case .seekCompleted = event.change { reportsSeek = true }
            }
        }
        defer { listener.cancel() }

        try #require(DecoderSessions.loseCurrent())
        film.engine.setInBackground(false)
        if waits {
            try await eventually("a new decoder") { film.seeks == seeks + 1 && film.player.state == .paused }
            #expect(film.player.state == .paused && film.position == paused)
        }
        film.player.play()

        let picture = try await film.watch(for: 2)
        #expect(picture.longestStand < 0.5)
        #expect(film.decoder == film.hardware)
        #expect(film.requests == 1, "The display mode is asked for again")
        #expect(!reportsSeek, "An app would take it for a seek of its own")
    }

    /// A pause leaves pictures unshown that mpv has already handed over.
    @Test(arguments: [MPVPlayerConfiguration.VideoOutput.sampleBuffer, .metal])
    func `a film paused after it played keeps its picture`(output: MPVPlayerConfiguration.VideoOutput) async throws {
        let film = try await Film(output: output)
        defer { film.close() }

        for round in 0 ..< 5 {
            film.player.play()
            try await Task.sleep(for: .milliseconds(500 + round * 9))
            let paused = try #require(await film.engine.pauseAndWait()).seconds
            let seeks = film.seeks
            try #require(DecoderSessions.loseCurrent())
            film.engine.setInBackground(false)
            try await eventually("a new decoder") { film.seeks == seeks + 1 && film.player.state == .paused }
            // The time of a pause can be inside a picture. The new time is that picture's start.
            let moved = film.position - paused
            #expect(moved < 0.001 && moved > -Film.pictureDuration, "The picture moves by \(moved)")
            #expect(film.decoder == film.hardware)
        }
    }

    @Test(arguments: [false, true])
    func `a start at a host time right after the return keeps that time`(hasPlayed: Bool) async throws {
        // The null output can't start at a given time.
        let film = try await Film(options: ["audio": "no"])
        defer { film.close() }
        if hasPlayed {
            film.player.play()
            try await eventually("playback") { film.position > 1.5 }
            _ = await film.engine.pauseAndWait()
        }
        let paused = film.position

        try #require(DecoderSessions.loseCurrent())
        let start = DispatchTime.now().uptimeNanoseconds + 700_000_000
        film.engine.setInBackground(false)
        film.player.play(atHostTime: start)

        try await Task.sleep(for: .milliseconds(500))
        #expect(film.position < paused + 0.05, "The film starts too early")
        try await Task.sleep(for: .milliseconds(1200))
        let (position, now) = film.engine.queue.sync { (film.engine.getDouble("time-pos") ?? 0, DispatchTime.now().uptimeNanoseconds) }
        let expected = paused + Double(now - start) / 1e9
        // Up to a picture behind for the pause inside one, and another for the picture on screen.
        #expect(position - expected < 0.02 && expected - position < 0.1, "The picture is at \(position) instead of \(expected)")
        #expect(film.decoder == film.hardware)
    }

    /// Each return changes `hwdec` once more, and a start can come at any moment of it.
    @Test
    func `every return makes a new decoder`() async throws {
        let film = try await Film()
        defer { film.close() }

        for round in 0 ..< 12 {
            try #require(DecoderSessions.loseCurrent())
            film.engine.setInBackground(false)
            try await Task.sleep(for: .milliseconds(round * 7))
            film.player.play()
            let picture = try await film.watch(for: 0.4)
            #expect(picture.longestStand < 0.3 && film.decoder == film.hardware, "Round \(round)")
            #expect(await film.engine.pauseAndWait() != nil)
        }
    }

    /// The picture stands for the first second. A new decoder would take the sound back to it.
    @Test(arguments: [0.6, 1.6])
    func `a film that fell back to software returns to hardware without going back`(seconds: Double) async throws {
        let film = try await Film(at: .seconds(8.5))
        defer { film.close() }
        film.player.play()
        try await eventually("playback") { film.position > 8.8 }

        DecoderSessions.allow(false)
        try await eventually("software") { film.decoder == "no" }
        try await Task.sleep(for: .seconds(seconds))
        DecoderSessions.allow(true)
        let seeks = film.seeks
        var last = film.sound ?? 0
        film.engine.setInBackground(false)

        try await eventually("hardware", timeout: .seconds(5)) {
            let isBack = film.seeks == seeks + 1 && film.decoder == film.hardware
            guard let sound = film.sound else { return false }

            #expect(sound > last - 0.1, "The sound goes back from \(last) to \(sound)")
            last = sound
            return isBack
        }
        let picture = try await film.watch(for: 0.5)
        #expect(picture.longestStand < 0.3)
    }

    @Test
    func `a pause while the picture stands brings hardware back at once`() async throws {
        let film = try await Film(at: .seconds(2))
        defer { film.close() }
        film.player.play()
        try await eventually("playback") { film.position > 2.3 }
        DecoderSessions.allow(false)
        try await eventually("software") { film.decoder == "no" }
        try await Task.sleep(for: .milliseconds(600))
        DecoderSessions.allow(true)
        film.engine.setInBackground(false)
        let seeks = film.seeks

        let paused = try #require(await film.engine.pauseAndWait(), "The new decoder must not end the wait for the pause").seconds
        try await eventually("a new decoder") { film.seeks == seeks + 1 && film.player.state == .paused }
        #expect(abs(film.position - paused) < Film.pictureDuration)
        film.player.play()
        let picture = try await film.watch(for: 1)
        #expect(picture.longestStand < 0.3)
        #expect(film.decoder == film.hardware)
    }

    @Test
    func `a film playing in hardware is left alone, also in its next pause`() async throws {
        let film = try await Film()
        defer { film.close() }
        film.player.play()
        try await eventually("playback") { film.position > 1.3 }
        let seeks = film.seeks

        film.engine.setInBackground(false)
        try await film.watch(for: 1.5)
        #expect(film.engine.queue.sync { film.engine.hardwareReturn } == nil)
        #expect(await film.engine.pauseAndWait() != nil)
        try await Task.sleep(for: .milliseconds(300))
        #expect(film.seeks == seeks)
    }

    @Test
    func `a seek back after the return shows as well that the decoder is alive`() async throws {
        let film = try await Film(at: .seconds(11))
        defer { film.close() }
        film.player.play()
        try await eventually("playback") { film.position > 11.2 }

        film.engine.setInBackground(false)
        film.engine.seek(to: .seconds(2))
        try await eventually("the seek") { film.position > 2.2 && film.position < 4 }
        try await film.watch(for: 1.5)
        #expect(film.engine.queue.sync { film.engine.hardwareReturn } == nil)
    }

    /// mpv finds a lost decoder only with the next pictures. Those that it had before still come up.
    @Test
    func `a loss that mpv finds after the return counts`() async throws {
        let film = try await Film(at: .seconds(8.5))
        defer { film.close() }
        film.player.play()
        try await eventually("playback") { film.position > 8.8 }
        let seeks = film.seeks

        try #require(DecoderSessions.loseCurrent())
        film.engine.setInBackground(false)
        #expect(film.decoder == film.hardware)
        try await eventually("a new decoder", timeout: .seconds(4)) { film.seeks == seeks + 1 && film.decoder == film.hardware }
    }

    @Test(arguments: [false, true], [false, true])
    func `a film opened in the background gets its hardware decoder at the return`(
        isAlreadyLoading: Bool,
        isPlaying: Bool
    ) async throws {
        let film = try await Film(isAllowed: false, background: isAlreadyLoading ? .whileLoading : .beforeLoad)
        defer { film.close() }
        #expect(film.decoder == "no")
        if isPlaying {
            film.player.play()
            try await eventually("playback") { film.position > 1.3 }
        }
        let seeks = film.seeks

        DecoderSessions.allow(true)
        film.engine.setInBackground(false)
        try await eventually("a new decoder") { film.seeks == seeks + 1 && film.decoder == "videotoolbox" }
    }

    @Test
    func `a film opened in front that was never decoded in hardware is left in software`() async throws {
        let film = try await Film(isAllowed: false)
        defer { film.close() }
        #expect(film.decoder == "no")
        DecoderSessions.allow(true)
        let seeks = film.seeks

        film.engine.setInBackground(false)
        try await Task.sleep(for: .milliseconds(300))
        #expect(film.seeks == seeks)
        film.player.play()
        film.engine.setInBackground(false)
        try await film.watch(for: 1)
        #expect(film.seeks == seeks && film.decoder == "no")
    }

    @Test
    func `a return during a seek waits for it`() async throws {
        let film = try await Film()
        defer { film.close() }
        let seeks = film.seeks

        film.engine.seek(to: .seconds(11))
        film.engine.setInBackground(false)
        try #require(DecoderSessions.loseCurrent())
        try await eventually("the seek and the new decoder") { film.seeks == seeks + 2 && film.player.state == .paused }
        #expect(abs(film.position - 11) < 0.05)
        #expect(film.decoder == film.hardware)
    }

    @Test
    func `a return changes nothing for a file that is replaced, stopped or closed`() async throws {
        let film = try await Film()
        defer { film.close() }

        film.engine.setInBackground(false)
        film.player.load(TestPaths.baselineMedia, playAutomatically: false, startTime: .seconds(2))
        film.engine.setInBackground(false)
        try await eventually("the next file") {
            film.player.state == .paused && film.position > 1.9 &&
                film.engine.queue.sync { film.engine.sourceURL } == TestPaths.baselineMedia
        }
        #expect(film.decoder == film.hardware)

        film.player.stop()
        film.engine.setInBackground(false)
        film.engine.shutdownSynchronously()
        film.engine.setInBackground(false)
        #expect(film.player.lastError == nil)
    }

    @Test
    func `only a return from the background counts`() {
        let center = NotificationCenter()
        let background = Notification.Name("background")
        let active = Notification.Name("active")
        var changes: [Bool] = []
        let observer = MPVBackgroundObserver(center: center, background: background, active: active) { changes.append($0) }

        for name in [active, active, background, active, active, background, active] {
            center.post(name: name, object: nil)
        }
        #expect(changes == [true, false, true, false])
        withExtendedLifetime(observer) {}
    }
}

/// A paused film with a display target that counts its requests.
@MainActor
private final class Film {

    enum Background {

        case never
        case beforeLoad
        case whileLoading
    }

    /// 24 pictures a second. Matroska rounds their times to milliseconds, so some last 42 ms.
    static let pictureDuration = 1.0 / 24 + 0.001

    let fixture: PlaybackFixture
    let target = MPVDisplayPreparationTests.Target()
    let hardware: String?

    var player: MPVPlayer { fixture.player }
    var engine: MPVSession { fixture.player.engine! }
    var requests: Int { target.requests.count }
    var decoder: String? { engine.queue.sync { engine.getString("hwdec-current") } }
    var position: Double { engine.queue.sync { engine.getDouble("time-pos") ?? 0 } }
    /// None while a seek empties the output.
    var sound: Double? { engine.queue.sync { engine.getDouble("audio-pts") } }
    /// A new decoder comes with a seek.
    var seeks: UInt64 { engine.queue.sync { engine.lifecycleDiagnostics.seekingStateTransitions } }

    init(
        output: MPVPlayerConfiguration.VideoOutput = .sampleBuffer,
        at start: Duration = .seconds(1),
        isAllowed: Bool = true,
        background: Background = .never,
        options: [String: String] = [:]
    ) async throws {
        try #require(DecoderSessions.observe())
        DecoderSessions.allow(isAllowed)
        fixture = PlaybackFixture(configuration: .init(
            additionalOptions: ["ao": "null"].merging(options) { _, new in new },
            automaticallyPlays: false,
            videoOutput: output
        ))
        target.startsSwitchOnApply = false
        fixture.surface.displayMatchingTargetOverrideForTesting = target
        let engine = fixture.player.engine!
        engine.setInBackground(background == .beforeLoad)
        if background == .whileLoading {
            // The file has started, and mpv waits for the answer before it decodes.
            engine.queue.sync {
                engine.native.continueHook = { [weak engine] _, hook in
                    engine?.setInBackground(true)
                    engine?.queue.async {
                        guard let handle = engine?.handle else { return }

                        mpv_hook_continue(handle, hook)
                    }
                    return 0
                }
            }
        }
        do {
            try await fixture.loadPaused(TestPaths.testMedia("video-h264-long-gop.mkv"), at: start)
        } catch {
            fixture.close()
            throw error
        }
        hardware = engine.queue.sync { engine.getString("hwdec-current") }
    }

    func close() {
        DecoderSessions.allow(true)
        fixture.close()
    }

    @discardableResult
    func watch(for duration: Double) async throws -> (longestStand: Double, position: Double) {
        let clock = ContinuousClock()
        let start = clock.now
        var last = (time: start, position: position)
        var longest = 0.0
        while clock.now < start + .seconds(duration) {
            try await Task.sleep(for: .milliseconds(5))
            let now = position
            longest = max(longest, (clock.now - last.time) / .seconds(1))
            if now != last.position {
                last = (clock.now, now)
            }
        }
        return (longest, last.position)
    }
}
#endif

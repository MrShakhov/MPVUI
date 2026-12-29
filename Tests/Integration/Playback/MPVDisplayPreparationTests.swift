import CoreMedia
import Foundation
import Libmpv
@testable import MPVCore
@testable import MPVUI
import Observation
import Synchronization
import Testing

@Suite(.tags(.integration), .serialized)
@MainActor
struct MPVDisplayPreparationTests {

    final class Target: MPVDisplayMatchingTarget {

        var isMatchingEnabled = true
        var isModeSwitchInProgress = false
        var startsSwitchOnApply = true
        var requests: [MPVDisplayMatchingContent?] = []
        var onChange: (@MainActor () -> Void)?
        var onApply: (@MainActor () -> Void)?

        var identity: ObjectIdentifier {
            ObjectIdentifier(self)
        }

        func apply(_ content: MPVDisplayMatchingContent?) -> Bool {
            requests.append(content)
            onApply?()
            if content != nil, startsSwitchOnApply {
                isModeSwitchInProgress = true
            }
            return true
        }

        func observeChanges(_ onChange: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
            self.onChange = onChange
            return { [weak self] in self?.onChange = nil }
        }

        func startSwitch() {
            isModeSwitchInProgress = true
            onChange?()
        }

        func endSwitch() {
            isModeSwitchInProgress = false
            onChange?()
        }
    }

    /// Keeps every value of the media information that another one replaces.
    /// The first frame may follow a hint within milliseconds, so the time of a request tells too little.
    @MainActor
    private final class MediaRecorder {

        private(set) var values: [MPVMediaInformation] = []
        private let player: MPVPlayer

        init(_ player: MPVPlayer) {
            self.player = player
            observe()
        }

        private func observe() {
            withObservationTracking { _ = player.mediaInformation } onChange: { [weak self] in
                // Called on the main actor before the new value is set.
                MainActor.assumeIsolated { self?.record() }
            }
        }

        private func record() {
            values.append(player.mediaInformation)
            observe()
        }
    }

    @Test
    func `a later display hold stops reporting playing until the clock can resume`() async throws {
        let fixture = PlaybackFixture(configuration: .init(additionalOptions: ["ao": "null"]))
        defer { fixture.close() }
        let player = fixture.player
        let target = Target()
        target.startsSwitchOnApply = false
        fixture.surface.displayMatchingTargetOverrideForTesting = target
        player.load(TestPaths.baselineMedia)
        try await eventually("advancing before switch") { player.state == .playing && player.position > .milliseconds(200) }

        target.startSwitch()
        try await eventually("busy display") { player.isDisplayModeSwitchInProgress }
        try await Task.sleep(for: .milliseconds(200))
        let held = player.position
        try await Task.sleep(for: .milliseconds(300))
        #expect(abs((player.position - held).seconds) < 0.05)
        #expect(player.state == .ready)
        #expect(player.isPlaybackReady && !player.isPaused)
        target.endSwitch()
        try await eventually("clock advances after release") {
            player.state == .playing && player.position > held + .milliseconds(200)
        }
    }

    #if os(tvOS)
    @Test
    func `attached player reuses its mode across a stop and reload until audio-only playback`() async throws {
        let fixture = PlaybackFixture(configuration: .init(additionalOptions: ["ao": "null"]))
        defer { fixture.close() }
        let player = fixture.player
        let target = Target()
        target.startsSwitchOnApply = false
        fixture.surface.displayMatchingTargetOverrideForTesting = target

        player.load(TestPaths.baselineMedia)
        try await eventually("first video playing") { player.state == .playing && player.hasVideoFrame }
        try #require(target.requests.count == 1 && target.requests[0] != nil)
        player.stop()
        fixture.surface.updateRenderingConfiguration()
        #expect(target.requests.count == 1)

        player.load(TestPaths.baselineMedia)
        try await eventually("next video playing") { player.state == .playing && player.hasVideoFrame }
        #expect(target.requests.count == 1)

        try player.load(TestPaths.testMedia("audio-pcm-stereo.mka"))
        try await eventually("audio playback releases the display mode") {
            player.state == .playing && target.requests.last == .some(nil)
        }
        #expect(target.requests.count == 2)
    }

    @Test(arguments: [false, true])
    func `autoplay holds the clock through a delayed HDMI switch`(attachAfterLoad: Bool) async throws {
        let player = MPVPlayer(configuration: .init(additionalOptions: ["ao": "null"]))
        if attachAfterLoad {
            player.load(TestPaths.baselineMedia)
            try await eventually("video discovered before attaching") { !player.videoTracks.isEmpty }
        }
        let fixture = PlaybackFixture(player: player)
        defer { fixture.close() }
        let target = Target()
        target.startsSwitchOnApply = false
        fixture.surface.displayMatchingTargetOverrideForTesting = target
        if !attachAfterLoad {
            player.load(TestPaths.baselineMedia)
        }

        try await eventually("autoplay submits display criteria") { target.requests.contains { $0 != nil } }
        try await Task.sleep(for: .milliseconds(200))
        #expect(!player.isPaused)
        #expect(player.state != .playing && player.position < .milliseconds(100))
        target.startSwitch()
        try await eventually("switch starts with the decoder ready") { player.isDisplayModeSwitchInProgress && player.isPlaybackReady }
        #expect(player.state != .playing && player.position < .milliseconds(100))
        target.endSwitch()
        try await Task.sleep(for: .milliseconds(200))
        #expect(player.state != .playing && player.position < .milliseconds(100))
        try await eventually("autoplay starts after settling without a play call") {
            player.state == .playing && player.position > .milliseconds(300)
        }
    }

    @Test(arguments: [false, true])
    func `finishing an autoplay switch respects pause and replacement`(replace: Bool) async throws {
        let fixture = PlaybackFixture(configuration: .init(additionalOptions: ["ao": "null"]))
        defer { fixture.close() }
        let player = fixture.player
        let target = Target()
        fixture.surface.displayMatchingTargetOverrideForTesting = target
        player.load(TestPaths.baselineMedia)
        try await eventually("autoplay waits for switch") { player.isDisplayModeSwitchInProgress }
        if replace {
            player.load(TestPaths.baselineMedia, playAutomatically: false)
        } else {
            player.pause()
        }
        target.endSwitch()
        try await eventually("requested pause reaches native playback") { player.isPaused && player.state == .paused }
        try await Task.sleep(for: .milliseconds(650))
        #expect(player.isPaused && player.state == .paused && player.position < .milliseconds(100))
    }

    @Test
    func `autoplay recovers when the display keeps reporting a switch`() async throws {
        let fixture = PlaybackFixture(configuration: .init(additionalOptions: ["ao": "null"]))
        defer { fixture.close() }
        let player = fixture.player
        let target = Target()
        fixture.surface.displayMatchingTargetOverrideForTesting = target
        player.load(TestPaths.baselineMedia)
        try await eventually("first frame held for the display") {
            player.isDisplayModeSwitchInProgress && player.isPlaybackReady && player.hasVideoFrame
        }
        #expect(player.position < .milliseconds(100))
        try await eventually("autoplay advances despite the stalled switch", timeout: .seconds(12)) {
            player.state == .playing && player.position > .milliseconds(300)
        }
        #expect(player.isDisplayModeSwitchInProgress)
        #expect(target.requests.count == 1)
        target.endSwitch()
        #expect(!player.isDisplayModeSwitchInProgress)
        #expect(player.lastError == nil)
    }

    @Test(arguments: [false, true])
    func `autoplay bypasses the display wait for audio or disabled system matching`(audioOnly: Bool) async throws {
        let fixture = PlaybackFixture(configuration: .init(additionalOptions: ["ao": "null"]))
        defer { fixture.close() }
        let target = Target()
        target.isMatchingEnabled = audioOnly
        fixture.surface.displayMatchingTargetOverrideForTesting = target
        let file = audioOnly ? "audio-pcm-stereo.mka" : "baseline.mp4"
        try fixture.player.load(TestPaths.testMedia(file))

        try await eventually("audio track discovered") { !fixture.player.audioTracks.isEmpty }
        try await eventually("playback advances without display preparation", timeout: .seconds(3)) {
            fixture.player.position > .milliseconds(200)
        }
        #expect(target.requests.compactMap(\.self).isEmpty)
    }
    #endif

    @Test
    func `paused load prepares display and plays only after an explicit request`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        let target = Target()
        fixture.surface.displayMatchingTargetOverrideForTesting = target
        fixture.player.load(TestPaths.baselineMedia, playAutomatically: false)
        let preparation = Task { await fixture.player.prepareDisplayMatching() }
        try await eventually("criteria submitted while paused") {
            target.requests.contains { $0 != nil } && fixture.player.isDisplayModeSwitchInProgress
        }
        #expect(fixture.player.isPaused)
        #expect(fixture.player.position < .milliseconds(200))
        target.endSwitch()
        #expect(await preparation.value == .switchCompleted)
        #expect(fixture.player.isPaused)
        #expect(!fixture.player.isDisplayModeSwitchInProgress)
        #expect(fixture.player.position < .milliseconds(200))

        fixture.player.play()
        try await eventually("play after preparation") {
            fixture.player.state == .playing && fixture.player.position > .milliseconds(300)
        }
        #expect(target.requests.compactMap(\.self).count == 1)
    }

    @Test(arguments: [
        ("video-h264-long-gop.mkv", "bt.1886"),
        ("video-h264-long-gop.mp4", "bt.1886"),
        ("video-h264-long-gop.ts", "bt.1886"),
        ("video-hevc-8bit.mkv", "bt.1886"),
        ("video-av1-10bit.mkv", "bt.1886"),
        ("color-hdr10.mkv", "pq"),
        ("color-hlg.mkv", "hlg"),
        ("color-hlg-h264-header.mkv", "hlg"),
        ("color-hdr10-vp9-container.mkv", "pq"),
        // An SEI message may replace this transfer function with HLG.
        ("color-bt2020.mkv", nil),
        // VP9 has no header outside its frames, and the container declares nothing.
        ("video-vp9.mkv", nil),
    ] as [(String, String?)])
    func `a track declares its transfer function when the decoder opens`(file: String, expected: String?) async throws {
        let session = try NativePlaybackSession(options: ["pause": "yes"])
        defer { session.close() }
        try await session.load(TestPaths.testMedia(file))

        #expect(session.property("current-tracks/video/declared-gamma")?.stringValue == expected)
    }

    @Test(arguments: [
        ("video-h264-long-gop.mkv", false),
        ("video-hevc-8bit.mkv", false),
        ("color-hdr10.mkv", true),
        ("color-hlg-h264-header.mkv", true),
        ("color-bt2020.mkv", false),
        ("video-vp9.mkv", false),
    ], [MPVPlayerConfiguration.VideoOutput.sampleBuffer, .metal])
    func `an item asks for its mode once`(item: (file: String, isHDR: Bool), output: MPVPlayerConfiguration.VideoOutput) async throws {
        let fixture = PlaybackFixture(configuration: .init(
            additionalOptions: ["ao": "null"],
            automaticallyPlays: false,
            videoOutput: output
        ))
        defer { fixture.close() }
        let target = Target()
        target.startsSwitchOnApply = false
        fixture.surface.edrHeadroomOverrideForTesting = (current: 2, potential: 8)
        fixture.surface.displayMatchingTargetOverrideForTesting = target
        try fixture.player.load(TestPaths.testMedia(item.file), playAutomatically: false)
        try await eventually("first frame decoded") {
            fixture.player.isPlaybackReady && fixture.player.mediaInformation.hdr.decoded != .unknown && !target.requests.isEmpty
        }
        let format = try #require(target.requests.compactMap(\.self).first?.makeFormatDescription())
        let transfer = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
        let hdr = [kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ, kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG] as [CFString]

        #expect(target.requests.count == 1)
        #expect(hdr.contains { $0 as String == transfer } == item.isHDR)
    }

    /// The core answers no reads from the start of decoding until the first frames are out.
    @Test(arguments: ["video-h264-long-gop.mkv", "color-hdr10.mkv"])
    func `a display hint is known before the first frame`(file: String) async throws {
        let fixture = PlaybackFixture(configuration: .init(
            additionalOptions: ["ao": "null"],
            videoOutput: .sampleBuffer
        ))
        defer { fixture.close() }
        let player = fixture.player
        let recorder = MediaRecorder(player)
        try player.load(TestPaths.testMedia(file), playAutomatically: true)
        try await eventually("playing") { player.state == .playing && player.hasVideoFrame }

        #expect(recorder.values.contains {
            $0.hdr.decoded == .unknown && MPVDisplayMatchingContent.knowsDynamicRange(of: $0)
                && MPVDisplayMatchingContent(media: $0, outputUsesHDR: true, videoOutput: .sampleBuffer) != nil
        })
    }

    /// Decoding goes on only once the hook is answered. A group prepares the display only when its player is ready.
    @Test(arguments: ["paused", "group", "automatic"], [false, true])
    func `decoding waits for the display request`(start: String, mainThreadIsBusy: Bool) async throws {
        let fixture = PlaybackFixture(configuration: .init(
            additionalOptions: ["ao": "null"],
            automaticallyPlays: false,
            videoOutput: .sampleBuffer
        ))
        defer { fixture.close() }
        let player = fixture.player
        let engine = try #require(player.engine)
        let target = Target()
        target.startsSwitchOnApply = false
        fixture.surface.displayMatchingTargetOverrideForTesting = target
        let requests = Mutex(0)
        target.onApply = { requests.withLock { $0 += 1 } }
        let answers = Mutex<[Int]>([])
        engine.queue.sync {
            engine.native.continueHook = { handle, id in
                answers.withLock { $0.append(requests.withLock { $0 }) }
                return mpv_hook_continue(handle, id)
            }
        }

        // A player's own load matches a display on tvOS only.
        try engine.load(
            TestPaths.testMedia("color-hdr10.mkv"),
            playAutomatically: start == "automatic",
            startTime: nil,
            generation: player.generation,
            waitForDisplayMatching: true
        )
        if start == "paused" {
            Task { await player.prepareDisplayMatching() }
        }
        if mainThreadIsBusy {
            // Lets the task above start its preparation first, as an application's would.
            await Task.yield()
            usleep(300_000)
        }
        try await eventually("frame ready") { player.hasVideoFrame && answers.withLock { $0.count } == 2 }
        if start == "group" {
            try await eventually("ready") { player.isPlaybackReady }
            await player.prepareDisplayMatching()
        }

        #expect(answers.withLock { $0 } == [0, 1])
        #expect(target.requests.count == 1)
    }

    /// Without its view a file plays its sound on. One that has none must open again when the view is back.
    @Test(arguments: ["selects its tracks", "waits for the display request"])
    func `a file without sound keeps its picture when its view leaves while it`(moment: String) async throws {
        let fixture = PlaybackFixture(configuration: .init(
            additionalOptions: ["ao": "null"],
            automaticallyPlays: false,
            videoOutput: .sampleBuffer
        ))
        defer { fixture.close() }
        let player = fixture.player
        let engine = try #require(player.engine)
        let answers = Mutex(0)
        if moment == "selects its tracks" {
            engine.queue.sync {
                engine.native.continueHook = { handle, id in
                    answers.withLock { $0 += 1 }
                    // The view leaves meanwhile. The session hears of it right after its answer.
                    usleep(50000)
                    return mpv_hook_continue(handle, id)
                }
            }
        }

        try engine.load(
            TestPaths.testMedia("color-hdr10.mkv"),
            playAutomatically: false,
            startTime: nil,
            generation: player.generation,
            waitForDisplayMatching: true
        )
        // The main thread stays busy, so the hook of the opened decoders waits for its answer.
        let deadline = ContinuousClock.now + .seconds(5)
        var isReached = false
        while ContinuousClock.now < deadline, !isReached {
            usleep(200)
            isReached = moment == "selects its tracks"
                ? answers.withLock { $0 } == 1
                : engine.queue.sync { engine.pendingDecodersHookID != nil }
        }
        #expect(isReached)
        fixture.surface.removeFromSuperview()
        try await Task.sleep(for: .milliseconds(200))
        #if os(macOS)
        fixture.window.contentView = fixture.surface
        #else
        fixture.window.addSubview(fixture.surface)
        #endif
        fixture.surface.activateRenderingSurface()

        try await eventually("the picture is back") { player.hasVideoFrame && player.state == .paused }
    }

    /// A video output outlives its item, and with it the last frame's rotation and size.
    @Test
    func `an item starts without the rotation and size of the one before`() async throws {
        let fixture = PlaybackFixture(configuration: .init(additionalOptions: ["ao": "null"], videoOutput: .sampleBuffer))
        defer { fixture.close() }
        let player = fixture.player
        try player.load(TestPaths.testMedia("codecs-avc-display-rotation.mp4"), playAutomatically: true)
        try await eventually("rotated video plays") { player.state == .playing && player.mediaInformation.rotation == 270 }
        let recorder = MediaRecorder(player)
        let next = try TestPaths.testMedia("color-hdr10.mkv")
        player.load(next, playAutomatically: true)
        try await eventually("next item plays") { player.state == .playing && player.mediaInformation.hdr.decoded != .unknown }

        let early = recorder.values.filter { $0.sourceURL == next && $0.hdr.decoded == .unknown }
        #expect(early.contains { !$0.tracks.isEmpty })
        #expect(early.map(\.rotation).allSatisfy { $0 == 0 })
        #expect(early.compactMap(\.dimensions).allSatisfy { $0.width == 320 && $0.height == 180 })
    }

    /// The header declares HDR, and the frames bring parameter sets that declare nothing.
    @Test(arguments: ["color-h264-wrong-header.mkv", "color-hevc-wrong-header.mkv"])
    func `decoded frames replace a wrong declaration`(file: String) async throws {
        let fixture = PlaybackFixture(configuration: .init(
            additionalOptions: ["ao": "null"],
            automaticallyPlays: false,
            videoOutput: .sampleBuffer
        ))
        defer { fixture.close() }
        let player = fixture.player
        try player.load(TestPaths.testMedia(file), playAutomatically: false)
        try await eventually("first frame decoded") {
            player.isPlaybackReady && player.mediaInformation.hdr.decoded != .unknown
        }
        let engine = try #require(player.engine)

        #expect(engine.queue.sync { engine.getString("current-tracks/video/declared-gamma") } == "pq")
        #expect(player.mediaInformation.hdr.decoded.transferFunction == .bt1886)
        #expect(player.mediaInformation.hdr.decoded.primaries == "bt.709")
        #expect(!player.mediaInformation.hdr.isHDRContent)
    }

    @Test
    func `preparation timeout leaves paused playback recoverable`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        let target = Target()
        fixture.surface.displayMatchingTargetOverrideForTesting = target
        fixture.player.load(TestPaths.baselineMedia, playAutomatically: false)
        try await eventually("initial paused frame") { fixture.player.isPlaybackReady }
        #expect(await fixture.player.prepareDisplayMatching(timeout: .milliseconds(20)) == .timedOut)
        #expect(fixture.player.isPaused)
        target.endSwitch()
        fixture.player.play()
        try await eventually("play after timeout") { fixture.player.position > .milliseconds(300) }
    }

    @Test
    func `settled replacement surface releases the previous display pause`() async throws {
        let fixture = PlaybackFixture()
        defer { fixture.close() }
        let switching = Target()
        fixture.surface.displayMatchingTargetOverrideForTesting = switching
        fixture.player.load(TestPaths.baselineMedia, playAutomatically: false)
        let preparation = Task { await fixture.player.prepareDisplayMatching() }
        defer { preparation.cancel() }
        try await eventually("original surface holds the display pause") {
            fixture.player.isDisplayModeSwitchInProgress
        }

        let successor = PlaybackFixture(player: fixture.player)
        defer { successor.close() }
        let settled = Target()
        settled.startsSwitchOnApply = false
        successor.surface.displayMatchingTargetOverrideForTesting = settled
        successor.surface.updateRenderingConfiguration()
        #expect(!fixture.player.isDisplayModeSwitchInProgress)

        fixture.player.play()
        try await eventually("replacement surface permits playback") {
            fixture.player.position > .milliseconds(300)
        }
    }

    @Test
    func `disabled and missing routes finish without waiting`() async {
        let player = MPVPlayer(configuration: .init(displayMatching: .disabled))
        #expect(await player.prepareDisplayMatching() == .disabled)
        let unattached = MPVPlayer()
        #expect(await unattached.prepareDisplayMatching() == .unavailable)
    }
}

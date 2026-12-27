import Foundation
@testable import MPVCore
@testable import MPVUI
import Synchronization
import Testing

/// The full coordinator runs on every supported platform. Only OS translation
/// belongs in the adapter integration tests.
@Suite(.tags(.unit), .serialized)
@MainActor
struct MPVDisplayMatchingLifecycleTests {

    @MainActor
    fileprivate final class Endpoint {

        var enabled = true
        var switching = false
        var rejectsContent = false
        var startsSwitchOnApply = false
        var requests: [MPVDisplayMatchingContent?] = []
        var observers: [UUID: @MainActor () -> Void] = [:]

        /// Criteria written during a switch overlap it with another one. tvOS
        /// then reports one end for two starts, and its flag stays set for good.
        var switchesOverlapped = false

        func notify() {
            for observer in Array(observers.values) {
                observer()
            }
        }

        func startSwitch() {
            switching = true
            notify()
        }

        func endSwitch() {
            switching = switchesOverlapped
            notify()
        }
    }

    fileprivate final class Target {

        let endpoint: Endpoint

        init(_ endpoint: Endpoint) {
            self.endpoint = endpoint
        }
    }

    private static let videoTrack = MPVMediaTrack(id: 1, type: .video, isSelected: true)

    @Test
    func `recreated adapters keep endpoint ownership and one subscription`() {
        let endpoint = Endpoint()
        let coordinator = MPVDisplayMatchingCoordinator()
        defer { coordinator.detach() }
        update(coordinator, endpoint: endpoint)
        update(coordinator, endpoint: endpoint, state: .paused)
        update(coordinator, endpoint: endpoint)

        #expect(endpoint.requests.count == 1)
        #expect(endpoint.observers.count == 1)
        #expect(coordinator.content?.refreshRate == Float(24000.0 / 1001))
    }

    @Test(arguments: [("h264", .bt1886), ("hevc", .bt1886), ("av1", .sRGB), ("hevc", .pq), ("hevc", .hlg)] as [(
        String,
        MPVTransferFunction
    )])
    func `a declared transfer function sets the mode once, before a frame decodes`(codec: String, transfer: MPVTransferFunction) {
        let endpoint = Endpoint()
        let coordinator = MPVDisplayMatchingCoordinator()
        defer { coordinator.detach() }
        let declared = MPVVideoSignal(transferFunction: transfer)
        let decoded = MPVVideoSignal(
            primaries: transfer.isHDR ? "bt.2020" : "bt.709",
            transferFunction: transfer,
            range: "limited",
            bitDepth: 10,
            maxContentLightLevel: 1000,
            maxFrameAverageLightLevel: 400
        )
        update(coordinator, endpoint: endpoint, state: .paused, codec: codec, source: declared, decoded: .unknown)

        #expect(endpoint.requests.count == 1, "The first frame may take long to decode.")
        #expect(coordinator.content?.signal.transferFunction == transfer)
        update(coordinator, endpoint: endpoint, state: .paused, codec: codec, source: declared, decoded: decoded)
        update(coordinator, endpoint: endpoint, state: .seeking, codec: codec, source: declared, decoded: decoded)
        update(coordinator, endpoint: endpoint, codec: codec, source: declared, decoded: decoded)

        #expect(endpoint.requests.count == 1, "The decoded signal and a seek keep the mode.")
        update(coordinator, endpoint: endpoint, state: .loading, generation: 2, codec: "vp9", source: declared, decoded: .unknown)
        update(coordinator, endpoint: endpoint, state: .paused, generation: 2, codec: "vp9", source: declared, decoded: .unknown)

        #expect(endpoint.requests.count == 1, "The next item in the same range and rate keeps the mode.")
        update(coordinator, endpoint: endpoint, fps: 25, state: .paused, generation: 3, source: declared, decoded: .unknown)

        #expect(endpoint.requests.count == 2)
        #expect(coordinator.content?.refreshRate == 25)
    }

    @Test(arguments: [(.bt1886, .pq), (.pq, .bt1886), (.pq, .hlg)] as [(MPVTransferFunction, MPVTransferFunction)])
    func `the decoded signal corrects a wrong declaration`(declared: MPVTransferFunction, actual: MPVTransferFunction) {
        let endpoint = Endpoint()
        let coordinator = MPVDisplayMatchingCoordinator()
        defer { coordinator.detach() }
        update(coordinator, endpoint: endpoint, source: .init(transferFunction: declared), decoded: .unknown)
        update(
            coordinator,
            endpoint: endpoint,
            source: .init(transferFunction: declared),
            decoded: .init(transferFunction: actual, bitDepth: 10)
        )

        #expect(endpoint.requests.count == 2)
        #expect(coordinator.content?.signal.transferFunction == actual)
    }

    @Test
    func `Dolby Vision waits for the decoder whatever its base layer declares`() {
        let endpoint = Endpoint()
        let coordinator = MPVDisplayMatchingCoordinator()
        defer { coordinator.detach() }
        let source = MPVVideoSignal(
            transferFunction: .pq,
            dolbyVisionProfile: 8,
            dolbyVisionLevel: 6,
            dolbyVisionBaseLayerCompatibilityID: 1
        )
        update(coordinator, endpoint: endpoint, state: .paused, source: source, decoded: .unknown)

        #expect(endpoint.requests.isEmpty)
        update(coordinator, endpoint: endpoint, state: .paused, source: source)

        #expect(endpoint.requests.count == 1)
    }

    @Test
    func `an item that declares no transfer function waits for the decoded signal`() {
        let endpoint = Endpoint()
        endpoint.startsSwitchOnApply = true
        let coordinator = MPVDisplayMatchingCoordinator()
        defer { coordinator.detach() }
        // Tracks, size and frame rate are known before the first frame
        // decodes; the decoded signal, with the range and bit depth, isn't.
        update(coordinator, endpoint: endpoint, state: .loading, source: .unknown, decoded: .unknown)
        update(coordinator, endpoint: endpoint, state: .paused, source: .unknown, decoded: .unknown)

        #expect(endpoint.requests.isEmpty)
        update(coordinator, endpoint: endpoint, state: .paused)

        #expect(endpoint.requests.count == 1)
        #expect(coordinator.content?.signal.bitDepth == 10)
        endpoint.switching = false
        endpoint.notify()
        update(coordinator, endpoint: endpoint, state: .paused)

        #expect(endpoint.requests.count == 1, "One switch per item.")
    }

    @Test
    func `switch and preference events drive the shared lifecycle`() {
        let endpoint = Endpoint()
        let coordinator = MPVDisplayMatchingCoordinator()
        var switches: [Bool] = []
        coordinator.displayModeSwitchDidChange = { switches.append($0) }
        defer { coordinator.detach() }
        update(coordinator, endpoint: endpoint)
        endpoint.switching = true
        endpoint.notify()
        update(coordinator, endpoint: endpoint, fps: 60)

        #expect(endpoint.requests.count == 1)
        endpoint.switching = false
        endpoint.notify()

        #expect(coordinator.content?.refreshRate == 60)
        #expect(switches == [true, false])
        endpoint.enabled = false
        endpoint.notify()

        #expect(coordinator.content == nil)
        endpoint.enabled = true
        endpoint.notify()

        #expect(coordinator.content?.refreshRate == 60)
        #expect(endpoint.requests.count == 4)
    }

    @Test
    func `speed changes update cadence and retain the latest value during a mode switch`() {
        let endpoint = Endpoint()
        let coordinator = MPVDisplayMatchingCoordinator()
        defer { coordinator.detach() }
        update(coordinator, endpoint: endpoint, fps: 24)
        update(coordinator, endpoint: endpoint, fps: 24, playbackRate: 1.5)

        #expect(coordinator.content?.refreshRate == 36)
        #expect(endpoint.requests.count == 2)
        endpoint.switching = true
        endpoint.notify()
        update(coordinator, endpoint: endpoint, fps: 24, playbackRate: 2)
        update(coordinator, endpoint: endpoint, fps: 24, playbackRate: 1)

        #expect(endpoint.requests.count == 2)
        endpoint.switching = false
        endpoint.notify()

        #expect(coordinator.content?.refreshRate == 24)
        #expect(endpoint.requests.count == 3)
    }

    @Test
    func `unsupported speed clears the old hint while missing metadata retains it`() {
        let endpoint = Endpoint()
        let coordinator = MPVDisplayMatchingCoordinator()
        defer { coordinator.detach() }
        update(coordinator, endpoint: endpoint, fps: 120)
        update(coordinator, endpoint: endpoint, fps: nil)

        #expect(coordinator.content?.refreshRate == 120)
        #expect(endpoint.requests.count == 1)
        update(coordinator, endpoint: endpoint, fps: 120, playbackRate: 3)

        #expect(coordinator.content == nil)
        #expect(endpoint.requests.count == 2)
        #expect(endpoint.requests[1] == nil)
        update(coordinator, endpoint: endpoint, fps: 120, playbackRate: 4)

        #expect(endpoint.requests.count == 2)
        update(coordinator, endpoint: endpoint, fps: 120)

        #expect(coordinator.content?.refreshRate == 120)
        #expect(endpoint.requests.count == 3)
    }

    @Test
    func `unsupported cadence waits for an active mode switch to finish`() {
        let endpoint = Endpoint()
        let coordinator = MPVDisplayMatchingCoordinator()
        defer { coordinator.detach() }
        update(coordinator, endpoint: endpoint, fps: 120)
        endpoint.switching = true
        endpoint.notify()
        update(coordinator, endpoint: endpoint, fps: 120, playbackRate: 3)

        #expect(coordinator.content?.refreshRate == 120)
        #expect(endpoint.requests.count == 1)
        endpoint.switching = false
        endpoint.notify()

        #expect(coordinator.content == nil)
        #expect(endpoint.requests.count == 2)
        #expect(endpoint.requests[1] == nil)
    }

    @Test
    func `handoff cancels the old subscription without clearing the successor`() {
        let endpoint = Endpoint()
        let old = MPVDisplayMatchingCoordinator()
        let current = MPVDisplayMatchingCoordinator()

        defer { old.detach()
            current.detach()
        }

        update(old, endpoint: endpoint)
        update(current, endpoint: endpoint)
        old.detach()

        #expect(endpoint.requests.count == 1)
        #expect(endpoint.observers.count == 1)
        update(current, endpoint: endpoint, state: .stopped)

        #expect(current.content != nil)
        #expect(endpoint.requests.count == 1)
        current.detach()

        #expect(endpoint.requests.count == 2)
        #expect(endpoint.requests.last == .some(nil))
        #expect(endpoint.observers.isEmpty)
    }

    @Test
    func `deinitialization clears owned criteria observations and the playback pause`() {
        let endpoint = Endpoint()
        var switches: [Bool] = []
        autoreleasepool {
            let coordinator = MPVDisplayMatchingCoordinator()
            coordinator.displayModeSwitchDidChange = { switches.append($0) }
            update(coordinator, endpoint: endpoint)
            endpoint.startSwitch()
        }
        #expect(switches == [true, false])
        endpoint.endSwitch()

        #expect(endpoint.observers.isEmpty)
        #expect(endpoint.requests.count == 2)
        #expect(endpoint.requests.last == .some(nil))
    }

    @Test
    func `deferred deinitialization cannot clear a successor's criteria`() async throws {
        let endpoint = Endpoint()
        let current = MPVDisplayMatchingCoordinator()
        defer { current.detach() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            DispatchQueue.main.async {
                let owner = Mutex<MPVDisplayMatchingCoordinator?>(MPVDisplayMatchingCoordinator())
                owner.withLock { update($0!, endpoint: endpoint) }
                let released = DispatchSemaphore(value: 0)
                DispatchQueue.global().async {
                    owner.withLock { $0 = nil }
                    released.signal()
                }
                // Keep this callback synchronous until final release queues
                // cleanup, then give the endpoint to its successor first.
                continuation.resume(with: Result {
                    try #require(released.wait(timeout: .now() + 2) == .success)
                    update(current, endpoint: endpoint, fps: 60)
                })
            }
        }
        try await eventually("retired display owner releases its observation") {
            endpoint.observers.count == 1
        }
        #expect(endpoint.requests.count == 2)
        #expect(endpoint.requests.last??.refreshRate == 60)
        #expect(endpoint.observers.count == 1)
    }

    @Test
    func `unsupported or disconnected routes release matching and the playback clock`() {
        let endpoint = Endpoint()
        let coordinator = MPVDisplayMatchingCoordinator()
        var switches: [Bool] = []
        coordinator.displayModeSwitchDidChange = { switches.append($0) }
        update(coordinator, endpoint: endpoint)
        endpoint.startSwitch()
        update(coordinator, endpoint: nil)

        #expect(coordinator.content == nil)
        #expect(!coordinator.isDisplayModeSwitchInProgress)
        #expect(switches == [true, false])
        endpoint.endSwitch()

        #expect(endpoint.observers.isEmpty)
        #expect(endpoint.requests.count == 2)
        #expect(endpoint.requests[1] == nil)
        endpoint.notify()
        update(coordinator, endpoint: nil)

        #expect(endpoint.requests.count == 2)
    }

    @Test
    func `idle stop and load of the same format never write criteria`() {
        let endpoint = Endpoint()
        let coordinator = MPVDisplayMatchingCoordinator()
        defer { coordinator.detach() }
        update(coordinator, endpoint: endpoint)
        update(coordinator, endpoint: endpoint, state: .stopped)
        update(coordinator, endpoint: endpoint, fps: nil, state: .idle)
        update(coordinator, endpoint: endpoint, fps: nil, state: .loading, generation: 2)
        update(coordinator, endpoint: endpoint, fps: nil, state: .paused, tracks: [Self.videoTrack], generation: 2)
        update(coordinator, endpoint: endpoint, state: .playing, tracks: [Self.videoTrack], generation: 2)

        #expect(endpoint.requests.count == 1)
        #expect(coordinator.content?.refreshRate == Float(24000.0 / 1001))
    }

    @Test
    func `a different next format replaces the criteria with no empty criteria in between`() {
        let endpoint = Endpoint()
        let coordinator = MPVDisplayMatchingCoordinator()
        defer { coordinator.detach() }
        update(coordinator, endpoint: endpoint)
        update(coordinator, endpoint: endpoint, state: .ended)
        update(coordinator, endpoint: endpoint, fps: nil, state: .paused, tracks: [Self.videoTrack], generation: 2)
        update(coordinator, endpoint: endpoint, fps: 25, state: .paused, tracks: [Self.videoTrack], generation: 2)

        #expect(endpoint.requests.count == 2)
        #expect(endpoint.requests.allSatisfy { $0 != nil })
        #expect(coordinator.content?.refreshRate == 25)
    }

    @Test
    func `an item with no video releases the criteria and its preparation`() async {
        let endpoint = Endpoint()
        let coordinator = MPVDisplayMatchingCoordinator()
        defer { coordinator.detach() }
        let audioOnly = [MPVMediaTrack(id: 1, type: .audio, isSelected: true)]
        update(coordinator, endpoint: endpoint)
        update(coordinator, endpoint: endpoint, state: .stopped)
        update(coordinator, endpoint: endpoint, fps: nil, state: .loading, isPaused: true, generation: 2)
        let wait = Task { await coordinator.prepare(timeout: .seconds(2)) }
        await Task.yield()
        #expect(endpoint.requests.count == 1, "Tracks are not known while loading.")
        update(coordinator, endpoint: endpoint, fps: nil, state: .paused, tracks: audioOnly, generation: 2)

        #expect(await wait.value == .unavailable)
        #expect(endpoint.requests.count == 2)
        #expect(endpoint.requests.last == .some(nil))
        #expect(coordinator.content == nil)
    }

    @Test
    func `cover art is not video, and releases the criteria`() {
        let endpoint = Endpoint()
        let coordinator = MPVDisplayMatchingCoordinator()
        defer { coordinator.detach() }
        let album = [
            MPVMediaTrack(id: 1, type: .video, codec: "mjpeg", isSelected: true, isAlbumArt: true),
            MPVMediaTrack(id: 1, type: .audio, codec: "flac", isSelected: true),
        ]
        update(coordinator, endpoint: endpoint)
        update(coordinator, endpoint: endpoint, state: .ended)
        update(coordinator, endpoint: endpoint, fps: nil, state: .playing, tracks: album, generation: 2)

        #expect(endpoint.requests.count == 2)
        #expect(endpoint.requests.last == .some(nil))
        #expect(coordinator.content == nil)
    }

    @Test
    func `a next item whose format stays unknown releases the criteria once it shows a frame`() {
        let endpoint = Endpoint()
        let coordinator = MPVDisplayMatchingCoordinator()
        defer { coordinator.detach() }
        update(coordinator, endpoint: endpoint)
        update(coordinator, endpoint: endpoint, state: .ended)
        update(coordinator, endpoint: endpoint, fps: nil, state: .paused, tracks: [Self.videoTrack], generation: 2)
        #expect(endpoint.requests.count == 1)
        update(
            coordinator,
            endpoint: endpoint,
            fps: nil,
            state: .playing,
            tracks: [Self.videoTrack],
            generation: 2,
            hasVideoFrame: true
        )

        #expect(endpoint.requests.count == 2)
        #expect(endpoint.requests.last == .some(nil))
    }

    @Test
    func `preparation for the next item waits for its format`() async throws {
        let endpoint = Endpoint()
        let coordinator = MPVDisplayMatchingCoordinator(settlingInterval: .milliseconds(10))
        defer { coordinator.detach() }
        update(coordinator, endpoint: endpoint)
        update(coordinator, endpoint: endpoint, state: .stopped)
        update(coordinator, endpoint: endpoint, fps: nil, state: .paused, tracks: [Self.videoTrack], generation: 2)
        var result: MPVDisplayMatchingPreparationResult?
        let wait = Task { result = await coordinator.prepare(timeout: .seconds(2)) }
        try await Task.sleep(for: .milliseconds(60))

        #expect(result == nil, "The previous item's criteria are not this item's format.")
        update(coordinator, endpoint: endpoint, state: .paused, tracks: [Self.videoTrack], generation: 2)
        await wait.value
        #expect(result == .noSwitchObserved)
        #expect(endpoint.requests.count == 1)
    }

    @Test
    func `detach releases kept criteria at once`() {
        let endpoint = Endpoint()
        let coordinator = MPVDisplayMatchingCoordinator()
        update(coordinator, endpoint: endpoint)
        update(coordinator, endpoint: endpoint, state: .idle)

        #expect(endpoint.requests.count == 1)
        coordinator.detach()

        #expect(endpoint.requests.count == 2)
        #expect(endpoint.requests.last == .some(nil))
    }

    @Test(arguments: [false, true])
    func `a surface that leaves during a switch releases its criteria when the switch ends`(deinitializes: Bool) {
        let endpoint = Endpoint()
        var coordinator: MPVDisplayMatchingCoordinator? = MPVDisplayMatchingCoordinator()
        autoreleasepool {
            update(coordinator!, endpoint: endpoint)
            endpoint.startSwitch()
            if !deinitializes { coordinator?.detach() }
            coordinator = nil
        }
        #expect(endpoint.requests.count == 1)
        endpoint.notify()

        #expect(endpoint.requests.count == 1, "A notification during the switch is not its end.")
        endpoint.endSwitch()

        #expect(!endpoint.switching)
        #expect(endpoint.requests.count == 2)
        #expect(endpoint.requests.last == .some(nil))
        #expect(endpoint.observers.isEmpty)
        endpoint.startSwitch()
        endpoint.endSwitch()

        #expect(endpoint.requests.count == 2)
    }

    @Test
    func `the next surface keeps the mode of one that left during a switch`() async {
        let endpoint = Endpoint()
        let old = MPVDisplayMatchingCoordinator()
        let current = MPVDisplayMatchingCoordinator(settlingInterval: .milliseconds(10))
        update(old, endpoint: endpoint)
        endpoint.startSwitch()
        old.detach()
        update(current, endpoint: endpoint, fps: nil, state: .loading, isPaused: true)

        #expect(current.isDisplayModeSwitchInProgress)
        #expect(endpoint.observers.count == 1)
        endpoint.endSwitch()

        #expect(!current.isDisplayModeSwitchInProgress)
        update(current, endpoint: endpoint, state: .paused)
        #expect(await current.prepare(timeout: .seconds(3)) == .noSwitchObserved)
        #expect(endpoint.requests.count == 1)
        current.detach()

        #expect(endpoint.requests.count == 2)
        #expect(endpoint.requests.last == .some(nil))
    }

    @Test
    func `the next surface replaces the mode of one that left during a switch once it ends`() {
        let endpoint = Endpoint()
        let old = MPVDisplayMatchingCoordinator()
        let current = MPVDisplayMatchingCoordinator()
        defer { current.detach() }
        update(old, endpoint: endpoint)
        endpoint.startSwitch()
        old.detach()
        update(current, endpoint: endpoint, fps: 60)

        #expect(endpoint.requests.count == 1)
        endpoint.endSwitch()

        #expect(!endpoint.switching)
        #expect(endpoint.requests.count == 2)
        #expect(endpoint.requests.last??.refreshRate == 60)
    }

    @Test
    func `the next surface doesn't take a mode it took over for its own item's`() {
        let endpoint = Endpoint()
        let old = MPVDisplayMatchingCoordinator()
        let current = MPVDisplayMatchingCoordinator()
        defer { current.detach() }
        update(old, endpoint: endpoint)
        endpoint.startSwitch()
        old.detach()
        // Both players count this generation as their first.
        update(current, endpoint: endpoint, fps: nil, state: .loading)
        endpoint.endSwitch()

        #expect(endpoint.requests.count == 1)
        update(current, endpoint: endpoint, fps: nil, hasVideoFrame: true)

        #expect(endpoint.requests.count == 2)
        #expect(endpoint.requests.last == .some(nil))
    }

    @Test(arguments: [false, true])
    func `an error or a disabled preference releases the criteria when the switch ends`(fails: Bool) {
        let endpoint = Endpoint()
        let coordinator = MPVDisplayMatchingCoordinator()
        defer { coordinator.detach() }
        update(coordinator, endpoint: endpoint)
        endpoint.startSwitch()
        if fails {
            update(coordinator, endpoint: endpoint, state: .failed(.playbackFailed(code: -1, message: "Test failure")))
        } else {
            endpoint.enabled = false
            endpoint.notify()
        }

        #expect(endpoint.requests.count == 1)
        endpoint.endSwitch()

        #expect(!endpoint.switching)
        #expect(endpoint.requests.count == 2)
        #expect(endpoint.requests.last == .some(nil))
        #expect(coordinator.content == nil)
    }

    @Test
    func `tracks arriving unselected or partial while a prepared item loads keep the criteria`() async {
        let endpoint = Endpoint()
        let coordinator = MPVDisplayMatchingCoordinator(settlingInterval: .milliseconds(10))
        defer { coordinator.detach() }
        update(coordinator, endpoint: endpoint)
        update(coordinator, endpoint: endpoint, state: .stopped)
        update(coordinator, endpoint: endpoint, fps: nil, state: .loading, isPaused: true, generation: 2)
        let wait = Task { await coordinator.prepare(timeout: .seconds(2)) }
        await Task.yield()
        // Device order 2026-12-14 16:49: the new item's tracks are listed
        // before mpv selects them, and preparation lets loading through.
        let audio = MPVMediaTrack(id: 1, type: .audio)
        update(coordinator, endpoint: endpoint, fps: nil, state: .loading, isPaused: true, tracks: [audio], generation: 2)
        update(
            coordinator,
            endpoint: endpoint,
            fps: nil,
            state: .loading,
            isPaused: true,
            tracks: [MPVMediaTrack(id: 1, type: .video), audio],
            generation: 2
        )
        update(
            coordinator,
            endpoint: endpoint,
            fps: nil,
            state: .paused,
            isPaused: true,
            tracks: [MPVMediaTrack(id: 1, type: .video), audio],
            generation: 2
        )

        #expect(endpoint.requests.count == 1)
        update(coordinator, endpoint: endpoint, state: .paused, isPaused: true, tracks: [Self.videoTrack, audio], generation: 2)
        #expect(await wait.value == .noSwitchObserved)
        #expect(endpoint.requests.count == 1)
    }

    @Test
    func `failed platform translation clears the hint and permits retry`() {
        let endpoint = Endpoint()
        let coordinator = MPVDisplayMatchingCoordinator()
        defer { coordinator.detach() }
        endpoint.rejectsContent = true
        update(coordinator, endpoint: endpoint)

        #expect(coordinator.content == nil)
        #expect(endpoint.requests.count == 2)
        #expect(endpoint.requests[1] == nil)
        endpoint.rejectsContent = false
        update(coordinator, endpoint: endpoint)

        #expect(coordinator.content != nil)
        #expect(endpoint.requests.count == 3)
    }

    @Test
    func `retired surface cannot release its successor's display pause`() {
        let player = MPVPlayer()
        let old = UUID()
        let current = UUID()
        player.activateRenderSurface(token: old)
        player.setDisplaySwitchInProgress(true, for: old)
        player.activateRenderSurface(token: current)
        player.setDisplaySwitchInProgress(true, for: current)
        player.setDisplaySwitchInProgress(false, for: old)
        #expect(player.isDisplayModeSwitchInProgress)
        player.setDisplaySwitchInProgress(false, for: current)
        #expect(!player.isDisplayModeSwitchInProgress)
    }

    @Test
    func `replacement preparation cancels the preceding wait and retains the current switch`() async throws {
        let endpoint = Endpoint()
        endpoint.startsSwitchOnApply = true
        let coordinator = MPVDisplayMatchingCoordinator(settlingInterval: .milliseconds(10))
        defer { coordinator.detach() }
        update(coordinator, endpoint: endpoint, state: .loading, isPaused: true)
        let first = Task { await coordinator.prepare(timeout: .seconds(3)) }
        try await eventually("first request") { endpoint.requests.count == 1 }
        let second = Task { await coordinator.prepare(timeout: .seconds(3)) }
        #expect(await first.value == .cancelled)
        endpoint.switching = false
        endpoint.notify()
        #expect(await second.value == .switchCompleted)
        #expect(endpoint.requests.count == 1)
    }

    @Test(arguments: [MPVPlaybackState.loading, .buffering])
    func `preparation submits initial criteria before playback starts`(state: MPVPlaybackState) async {
        let endpoint = Endpoint()
        let coordinator = MPVDisplayMatchingCoordinator(settlingInterval: .milliseconds(10))
        defer { coordinator.detach() }
        update(coordinator, endpoint: endpoint, state: state, isPaused: true)
        #expect(endpoint.requests.isEmpty)

        let result = await coordinator.prepare(timeout: .seconds(2))

        #expect(result == .noSwitchObserved)
        #expect(endpoint.requests.count == 1)
        #expect(coordinator.content?.refreshRate == Float(24000.0 / 1001))
        update(coordinator, endpoint: endpoint, state: .paused)
        #expect(endpoint.requests.count == 1)
    }

    @Test
    func `preparation observes a synchronous switch and waits for its end`() async throws {
        let endpoint = Endpoint()
        endpoint.startsSwitchOnApply = true
        let coordinator = MPVDisplayMatchingCoordinator(settlingInterval: .milliseconds(10))
        defer { coordinator.detach() }
        update(coordinator, endpoint: endpoint, state: .loading, isPaused: true)
        var result: MPVDisplayMatchingPreparationResult?
        let wait = Task { result = await coordinator.prepare(timeout: .seconds(2)) }
        try await eventually("initial display switch") { coordinator.isDisplayModeSwitchInProgress }
        #expect(result == nil)
        endpoint.switching = false
        endpoint.notify()
        await wait.value
        #expect(result == .switchCompleted)
        #expect(endpoint.requests.count == 1)
    }

    @Test
    func `late metadata and switch notifications restart settling`() async throws {
        let endpoint = Endpoint()
        let coordinator = MPVDisplayMatchingCoordinator(settlingInterval: .milliseconds(100))
        defer { coordinator.detach() }
        update(coordinator, endpoint: endpoint, fps: nil, state: .loading, isPaused: true)
        var result: MPVDisplayMatchingPreparationResult?
        let wait = Task { result = await coordinator.prepare(timeout: .seconds(3)) }
        await Task.yield()
        update(coordinator, endpoint: endpoint, state: .loading, isPaused: true)
        try await eventually("initial criteria") { endpoint.requests.count == 1 }
        endpoint.switching = true
        endpoint.notify()
        update(coordinator, endpoint: endpoint, fps: 60, state: .buffering, isPaused: true)
        #expect(result == nil)
        #expect(endpoint.requests.count == 1)
        let switchEnded = ContinuousClock.now
        endpoint.switching = false
        endpoint.notify()
        await wait.value
        #expect(switchEnded.duration(to: .now) >= .milliseconds(100))
        #expect(result == .switchCompleted)
        #expect(endpoint.requests.count == 2)
        #expect(coordinator.content?.refreshRate == 60)
    }

    @Test
    func `autoplay settles an observed switch even after its metadata deadline`() async throws {
        let endpoint = Endpoint()
        endpoint.startsSwitchOnApply = true
        let coordinator = MPVDisplayMatchingCoordinator(settlingInterval: .milliseconds(100))
        defer { coordinator.detach() }
        update(coordinator, endpoint: endpoint, state: .loading, isPaused: false)
        let wait = Task { await coordinator.prepare(timeout: .milliseconds(40), forAutoplay: true) }
        try await eventually("switch started") { coordinator.isDisplayModeSwitchInProgress }
        try await Task.sleep(for: .milliseconds(80))
        let switchEnded = ContinuousClock.now
        endpoint.switching = false
        endpoint.notify()
        #expect(await wait.value == .switchCompleted)
        #expect(switchEnded.duration(to: .now) >= .milliseconds(100))
    }

    @Test(arguments: [false, true])
    func `metadata and switch waits have a deadline`(switching: Bool) async {
        let endpoint = Endpoint()
        endpoint.switching = switching
        let coordinator = MPVDisplayMatchingCoordinator()
        defer { coordinator.detach() }
        update(coordinator, endpoint: endpoint, fps: nil, state: .loading, isPaused: true)
        let result = await coordinator.prepare(timeout: .milliseconds(20))
        #expect(result == .timedOut)
        // A timeout reports the observation honestly. It does not fabricate an
        // end notification or change the user's playback intent.
        #expect(coordinator.isDisplayModeSwitchInProgress == switching)
    }

    @Test
    func `disabled unsupported active and rejected requests report their outcome`() async {
        let endpoint = Endpoint()
        let coordinator = MPVDisplayMatchingCoordinator()
        defer { coordinator.detach() }
        #expect(await coordinator.prepare(timeout: .seconds(1)) == .unavailable)
        update(coordinator, endpoint: endpoint)
        #expect(await coordinator.prepare(timeout: .seconds(1)) == .requiresPausedPlayback)
        endpoint.enabled = false
        update(coordinator, endpoint: endpoint, state: .paused)
        #expect(await coordinator.prepare(timeout: .seconds(1)) == .disabled)
        endpoint.enabled = true
        update(coordinator, endpoint: endpoint, fps: 120, playbackRate: 3, state: .loading, isPaused: true)
        #expect(await coordinator.prepare(timeout: .seconds(1)) == .unavailable)
        #expect(coordinator.content == nil)
        endpoint.rejectsContent = true
        update(coordinator, endpoint: endpoint, state: .loading, isPaused: true)
        #expect(await coordinator.prepare(timeout: .seconds(1)) == .unavailable)
        #expect(coordinator.content == nil)
    }

    @Test
    func `task cancellation leaves criteria available for a subsequent wait`() async throws {
        let endpoint = Endpoint()
        endpoint.startsSwitchOnApply = true
        let coordinator = MPVDisplayMatchingCoordinator(settlingInterval: .milliseconds(10))
        defer { coordinator.detach() }
        update(coordinator, endpoint: endpoint, state: .loading, isPaused: true)
        let wait = Task { await coordinator.prepare(timeout: .seconds(3)) }
        try await eventually("criteria before cancellation") { endpoint.requests.count == 1 }
        wait.cancel()
        #expect(await wait.value == .cancelled)
        #expect(coordinator.content != nil)
        endpoint.switching = false
        endpoint.notify()
        #expect(await coordinator.prepare(timeout: .seconds(1)) == .noSwitchObserved)
        #expect(endpoint.requests.count == 1)
    }

    @Test(arguments: ["reload", "stop", "detach", "handoff", "play", "disable"])
    func `lifecycle changes finish outstanding preparation`(change: String) async throws {
        let endpoint = Endpoint()
        endpoint.startsSwitchOnApply = true
        let coordinator = MPVDisplayMatchingCoordinator()
        let successor = MPVDisplayMatchingCoordinator()
        defer { coordinator.detach()
            successor.detach()
        }
        update(coordinator, endpoint: endpoint, state: .loading, isPaused: true)
        let wait = Task { await coordinator.prepare(timeout: .seconds(3)) }
        try await eventually("preparation applies criteria") { endpoint.requests.count == 1 }
        var expected = MPVDisplayMatchingPreparationResult.cancelled
        switch change {
        case "reload": update(coordinator, endpoint: endpoint, state: .loading, isPaused: true, generation: 2)

        case "stop": update(coordinator, endpoint: endpoint, state: .stopped)

        case "detach": coordinator.detach()

        case "handoff": update(successor, endpoint: endpoint, state: .paused)

        case "play":
            update(coordinator, endpoint: endpoint)
            expected = .requiresPausedPlayback

        case "disable":
            endpoint.enabled = false
            endpoint.notify()
            expected = .disabled

        default: Issue.record("Unexpected case")
        }
        #expect(await wait.value == expected)
    }

    private func update(
        _ coordinator: MPVDisplayMatchingCoordinator,
        endpoint: Endpoint?,
        fps: Double? = 23.976,
        playbackRate: Double = 1,
        state: MPVPlaybackState = .playing,
        isPaused: Bool? = nil,
        tracks: [MPVMediaTrack] = [],
        generation: UInt64 = 1,
        hasVideoFrame: Bool = false,
        codec: String = "hevc",
        source: MPVVideoSignal = .init(primaries: "bt.2020", transferFunction: .pq),
        decoded: MPVVideoSignal = .init(primaries: "bt.2020", transferFunction: .pq, range: "limited", bitDepth: 10)
    ) {
        coordinator.update(
            target: endpoint.map(Target.init),
            media: .init(
                videoCodec: codec,
                dimensions: .init(width: 3840, height: 2160),
                framesPerSecond: fps,
                tracks: tracks,
                hdr: .init(source: source, decoded: decoded)
            ),
            mediaGeneration: generation,
            playbackRate: playbackRate,
            state: state,
            isActive: true,
            outputUsesHDR: true,
            videoOutput: .sampleBuffer,
            dolbyVisionStatus: .unknown,
            isPaused: isPaused,
            hasVideoFrame: hasVideoFrame
        )
    }
}

extension MPVDisplayMatchingLifecycleTests.Target: MPVDisplayMatchingTarget {

    var identity: ObjectIdentifier {
        ObjectIdentifier(endpoint)
    }

    var isMatchingEnabled: Bool {
        endpoint.enabled
    }

    var isModeSwitchInProgress: Bool {
        endpoint.switching
    }

    func apply(_ content: MPVDisplayMatchingContent?) -> Bool {
        endpoint.switchesOverlapped = endpoint.switchesOverlapped || endpoint.switching
        endpoint.requests.append(content)
        if content != nil, endpoint.startsSwitchOnApply, !endpoint.rejectsContent {
            endpoint.switching = true
        }
        return content == nil || !endpoint.rejectsContent
    }

    func observeChanges(_ onChange: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
        let id = UUID()
        endpoint.observers[id] = onChange
        return { [weak endpoint] in endpoint?.observers.removeValue(forKey: id) }
    }
}

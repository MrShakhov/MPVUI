import CoreMedia
import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.unit), .serialized)
@MainActor
struct MPVPlaybackEventTests {

    @Test
    func `slow timing consumers coalesce without losing lifecycle transitions`() async {
        let broadcaster = MPVPlaybackEventBroadcaster()
        let events = broadcaster.subscribe()
        let timing = broadcaster.subscribeToTiming()
        var snapshot = MPVSessionSnapshot()
        snapshot.generation = 4
        snapshot.duration = .seconds(100)
        snapshot.state = .loading
        broadcaster.reset(snapshot)
        snapshot.state = .paused
        snapshot.isPlaybackReady = true
        broadcaster.update(snapshot, features: snapshot.videoFeatureCapabilities)
        for index in 1 ... 1000 {
            snapshot.position = .milliseconds(index)
            broadcaster.update(snapshot, features: snapshot.videoFeatureCapabilities)
        }
        snapshot.state = .ended
        snapshot.isPlaybackReady = false
        broadcaster.update(snapshot, features: snapshot.videoFeatureCapabilities)
        snapshot.state = .failed(.seekUnavailable)
        broadcaster.update(snapshot, features: snapshot.videoFeatureCapabilities)
        broadcaster.publish(.error(.seekUnavailable, fatal: true))
        broadcaster.terminate()

        var states: [MPVPlaybackState] = []
        var readiness: [Bool] = []
        var errors = 0
        var count = 0

        for await event in events {
            count += 1
            switch event.change {
            case let .stateChanged(state):
                states.append(state)
            case let .readinessChanged(ready):
                readiness.append(ready)
            case .error:
                errors += 1
            default:
                break
            }
        }

        #expect(states == [.paused, .ended, .failed(.seekUnavailable)])
        #expect(readiness == [true, false])
        #expect(errors == 1 && count < 12)

        var ticks: [MPVPlaybackTiming] = []

        for await tick in timing {
            ticks.append(tick)
        }

        #expect(ticks.count == 1 && ticks[0].position == .seconds(1) && ticks[0].generation == 4)
    }

    @Test
    func `play pause intent is delivered even when buffering masks the transport state`() async {
        let broadcaster = MPVPlaybackEventBroadcaster()
        var snapshot = MPVSessionSnapshot()
        snapshot.state = .buffering
        broadcaster.reset(snapshot)
        let events = broadcaster.subscribe()
        snapshot.isPaused = false
        broadcaster.update(snapshot, features: snapshot.videoFeatureCapabilities)
        snapshot.isPaused = true
        broadcaster.update(snapshot, features: snapshot.videoFeatureCapabilities)
        broadcaster.terminate()
        var pauses: [Bool] = []

        for await event in events {
            if case let .pauseChanged(paused) = event.change {
                pauses.append(paused)
            }
        }

        #expect(pauses == [false, true])
    }

    @Test
    func `a position has the time it was read from mpv, and one that is set has none`() async throws {
        func now() -> UInt64 { UInt64(CMClockGetTime(CMClockGetHostTimeClock()).seconds * 1_000_000_000) }

        var timings: [(position: Duration, read: UInt64?)] = []
        let engine = MPVSession(configuration: .init(additionalOptions: ["ao": "null", "vid": "no"])) { emission in
            if case let .timing(position, read, _, _) = emission.update {
                timings.append((position, read))
            }
        }
        defer { engine.close() }

        let firstLoad = now()
        engine.load(TestPaths.baselineMedia, playAutomatically: true, startTime: nil, generation: 1)
        try await eventually("the first item plays") { timings.contains { $0.position > .milliseconds(200) } }

        let played = try timings.filter { $0.position > .zero }.map { try #require($0.read) }
        #expect(played.count > 1 && played == played.sorted())
        #expect(played.allSatisfy { (firstLoad ... now()).contains($0) })

        // Nothing is loaded after a stop, so mpv has no position to read.
        engine.stop(generation: 2)
        engine.seek(to: .seconds(2))
        engine.queue.sync { engine.publishTiming() }
        try await eventually("the target of the seek is published twice") {
            timings.count { $0.position == .seconds(2) } == 2
        }
        #expect(timings.filter { $0.position == .seconds(2) }.allSatisfy { $0.read == nil })

        // Back to zero, where the first item started: none of its times may go out with the new one.
        engine.seek(to: .zero)
        engine.queue.sync {}
        timings = []

        let secondLoad = now()
        engine.load(TestPaths.baselineMedia, playAutomatically: false, startTime: nil, generation: 3)
        try await eventually("the second item's start is read") { timings.contains { $0.read != nil } }
        #expect(timings.compactMap(\.read).allSatisfy { $0 >= secondLoad })
    }

    @Test
    func `a position that stays the same keeps the time it was first read`() throws {
        let engine = MPVSession(configuration: .init()) { _ in }
        defer { engine.close() }

        try engine.queue.sync {
            engine.didReadPosition(.seconds(2))
            let read = try #require(engine.lastPositionHostNanoseconds)

            engine.didReadPosition(.seconds(2))
            #expect(engine.lastPositionHostNanoseconds == read)
            engine.didReadPosition(.seconds(3))
            #expect(try #require(engine.lastPositionHostNanoseconds) > read)
        }
    }

    @Test
    func `the time of a position reaches the timing stream`() async {
        let player = MPVPlayer()
        var timing = player.makeTimingStream().makeAsyncIterator()
        #expect(await timing.next()?.positionHostNanoseconds == nil)

        player.applyTestEmission(.init(
            generation: nil,
            update: .timing(position: .seconds(2), hostNanoseconds: 5, duration: .seconds(20), isSeekable: true)
        ))
        #expect(await timing.next()?.positionHostNanoseconds == 5)
    }

    @Test
    func `subscriptions finish without retaining the player`() async throws {
        var player: MPVPlayer? = MPVPlayer()
        weak var owner: MPVPlayer?
        owner = player
        let events = try #require(player?.makeEventStream())
        let timing = try #require(player?.makeTimingStream())
        player = nil

        #expect(owner == nil)

        var count = 0

        for await _ in events {
            count += 1
        }

        #expect(count == 1)

        count = 0
        for await _ in timing {
            count += 1
        }

        #expect(count == 1)
    }

    @Test
    func `stale emissions cannot change readiness or emit operation results after stop`() async {
        let player = MPVPlayer()
        let generation = player.generation
        player.stop()
        var snapshot = MPVSessionSnapshot()
        snapshot.generation = generation
        snapshot.isPlaybackReady = true
        snapshot.state = .playing
        player.apply(.init(generation: generation, update: .playbackReady(true), snapshot: snapshot))

        #expect(player.generation != generation)
        #expect(!player.isPlaybackReady && player.state == .stopped)

        var iterator = player.makeEventStream().makeAsyncIterator()
        let initial = await iterator.next()

        #expect(initial?.generation == player.generation)

        guard case let .snapshot(value) = initial?.change else {
            Issue.record("Missing initial snapshot")

            return
        }

        #expect(!value.isPlaybackReady)
    }
}

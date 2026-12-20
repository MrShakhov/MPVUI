import AVFoundation
import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing

#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Exercise renderer replacement after the engine reports an unsupported
/// native frame. Real Dolby Vision capability tests cover that detection path.
@Suite(.tags(.integration, .dolbyVision), .serialized)
struct MPVVideoOutputStabilityTests {

    /// A display that switches modes only when the test says so. The surface reconciles its
    /// hold with the display's state, so a switch must come from the display.
    @MainActor
    private final class Display: MPVDisplayMatchingTarget {

        var isMatchingEnabled = true
        var isModeSwitchInProgress = false
        private var onChange: (@MainActor () -> Void)?

        var identity: ObjectIdentifier {
            ObjectIdentifier(self)
        }

        func apply(_ content: MPVDisplayMatchingContent?) -> Bool {
            true
        }

        func observeChanges(_ onChange: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
            self.onChange = onChange
            return { [weak self] in self?.onChange = nil }
        }

        func setSwitching(_ switching: Bool) {
            isModeSwitchInProgress = switching
            onChange?()
        }
    }

    @MainActor
    private final class Host {

        let player: MPVPlayer
        let surface: MPVPlatformVideoPlayer
        #if os(macOS)
        let window: NSWindow
        #else
        let window: UIWindow
        #endif

        init(player: MPVPlayer) {
            self.player = player
            surface = MPVPlatformVideoPlayer(player: player)
            #if os(macOS)
            window = NSWindow(
                contentRect: CGRect(x: 0, y: 0, width: 320, height: 180),
                styleMask: [.titled],
                backing: .buffered,
                defer: false
            )

            window.contentView = surface
            window.orderFront(nil)
            #else
            window = UIWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 180))

            let controller = UIViewController()
            controller.view.addSubview(surface)
            surface.frame = window.bounds
            window.rootViewController = controller
            window.makeKeyAndVisible()
            surface.setNeedsLayout()
            surface.layoutIfNeeded()
            #endif
            surface.activateRenderingSurface()
        }

        func close() {
            player.stop()
            surface.detach()
            #if os(macOS)
            window.orderOut(nil)
            window.contentView = nil
            #else
            window.isHidden = true
            window.rootViewController = nil
            #endif
        }
    }

    @MainActor
    @Test
    func `display headroom updates retain the native handle and paused position`() async throws {
        let player = MPVPlayer(configuration: .init(
            additionalOptions: ["ao": "null"],
            automaticallyPlays: false,
            hardwareDecoding: .disabled,
            videoOutput: .sampleBuffer
        ))

        let host = Host(player: player)
        defer { host.close() }
        player.load(TestPaths.baselineMedia, playAutomatically: false, startTime: .seconds(0.4))
        try await waitUntil("native video is paused") { player.state == .paused }

        let before = await player.lifecycleDiagnostics()

        for headroom in [4.0, 2.5, 1.0, 3.0] {
            player.updateSampleBufferOutput(
                displayCapabilities: MPVDisplayCapabilities(
                    hdrSupport: .supported,
                    currentEDRHeadroom: headroom,
                    potentialEDRHeadroom: 5
                ),
                configuredDynamicRange: .automatic
            )
        }

        let after = await player.lifecycleDiagnostics()

        #expect(after.handlesCreated == before.handlesCreated)
        #expect(after.handlesDestroyed == before.handlesDestroyed)
        #expect(after.loadCommands == before.loadCommands)
        #expect(after.seekCommands == before.seekCommands)
        #expect(abs(player.position.seconds - 0.4) < 0.15)
        #expect(player.isPaused)
        #expect(player.lastError == nil)
    }

    @MainActor
    @Test
    func `display switch suspends the clock and preserves a user pause during blackout`() async throws {
        let player = MPVPlayer(configuration: .init(
            additionalOptions: ["ao": "null"],
            hardwareDecoding: .disabled,
            videoOutput: .sampleBuffer
        ))

        let host = Host(player: player)
        defer { host.close() }
        let display = Display()
        host.surface.displayMatchingTargetOverrideForTesting = display
        player.load(TestPaths.baselineMedia)

        try await waitUntil("native video is playing") {
            player.state == .playing && player.position > .milliseconds(100)
        }

        display.setSwitching(true)
        try await waitUntil("the switch holds playback") { player.isDisplayModeSwitchInProgress }
        _ = await player.lifecycleDiagnostics()
        try await Task.sleep(for: .milliseconds(50))

        let position = player.position

        #expect(!player.isPaused)
        // Longer than the output's queue lead: a hold that plays the queued frames first shows by now.
        try await Task.sleep(for: .milliseconds(400))

        #expect(abs((player.position - position).seconds) < 0.05)
        player.pause()
        _ = await player.lifecycleDiagnostics()
        display.setSwitching(false)
        try await waitUntil("user pause survives display recovery") { player.state == .paused }

        #expect(player.isPaused)
        #expect(abs((player.position - position).seconds) < 0.05)
        player.play()

        try await waitUntil("playback resumes after user request") {
            player.position > position + .milliseconds(100)
        }

        #expect(player.lastError == nil)
    }

    @MainActor
    @Test(arguments: [false, true])
    func `a display switch stops at once and playback goes on from there`(afterUserPause: Bool) async throws {
        let player = MPVPlayer(configuration: .init(
            additionalOptions: ["ao": "null"],
            hardwareDecoding: .disabled,
            videoOutput: .sampleBuffer
        ))

        let host = Host(player: player)
        defer { host.close() }
        let display = Display()
        host.surface.displayMatchingTargetOverrideForTesting = display
        player.load(TestPaths.baselineMedia)

        try await waitUntil("native video is playing") {
            player.state == .playing && player.position > .milliseconds(100)
        }

        if afterUserPause {
            // The user's pause is still playing the frames queued when the switch starts.
            player.pause()
        }

        display.setSwitching(true)
        _ = await player.lifecycleDiagnostics()
        try await Task.sleep(for: .milliseconds(50))
        let held = player.position
        try await Task.sleep(for: .milliseconds(400))
        #expect(abs((player.position - held).seconds) < 0.05)

        let released = ContinuousClock.now
        display.setSwitching(false)

        if afterUserPause {
            _ = await player.lifecycleDiagnostics()
            try await Task.sleep(for: .milliseconds(100))
            #expect(player.state == .paused)
            #expect(abs((player.position - held).seconds) < 0.05)
        } else {
            try await waitUntil("playback goes on") { player.position > held + .milliseconds(100) }
            // Playback can't get further than the time passed unless it skipped film.
            let position = player.position
            #expect(position - held < released.duration(to: .now) + .milliseconds(50))
        }

        #expect(player.lastError == nil)
    }

    /// The display layer makes no room while its clock stands still, so a resume that waits for
    /// room before it starts the clock drops every frame until the layer is flushed.
    @MainActor
    @Test
    func `a short hold with a full display layer drops no frames`() async throws {
        let player = MPVPlayer(configuration: .init(
            // Fills the layer. With 500 ms or more the fault doesn't show.
            additionalOptions: ["ao": "null", "avfoundation-queue-lead-ms": "250"],
            hardwareDecoding: .disabled,
            videoOutput: .sampleBuffer
        ))

        let host = Host(player: player)
        defer { host.close() }
        let display = Display()
        host.surface.displayMatchingTargetOverrideForTesting = display
        player.load(TestPaths.baselineMedia)

        try await waitUntil("the display layer is full") {
            player.state == .playing && player.position > .seconds(1)
        }

        let engine = try #require(player.engine)
        func droppedFrames() -> Int64? {
            engine.queue.sync { engine.getInt64("frame-drop-count") }
        }
        let dropped = try #require(droppedFrames())

        for _ in 0 ..< 4 {
            display.setSwitching(true)
            try await waitUntil("the switch holds playback") {
                engine.queue.sync { engine.getFlag("playback-hold") == true }
            }
            let held = player.position
            display.setSwitching(false)
            // Longer than the queue lead: a frame the layer doesn't take is dropped at its deadline.
            try await waitUntil("playback goes on") { player.position > held + .seconds(1) }
            #expect(droppedFrames() == dropped)
        }

        #expect(player.lastError == nil)
    }

    @MainActor
    private func waitUntil(_ context: String, _ predicate: () -> Bool) async throws {
        for _ in 0 ..< 300 {
            if predicate() {
                return
            }

            try await Task.sleep(for: .milliseconds(20))
        }

        try #require(predicate(), "Video output timed out: \(context)")
    }
}

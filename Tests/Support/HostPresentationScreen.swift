#if os(macOS)
import AppKit
import AVFoundation
import CoreVideo
import Foundation

/// A window with the two layers the output draws into.
@MainActor
final class HostPresentationScreen {

    let video = AVSampleBufferDisplayLayer()
    let subtitles = AVSampleBufferDisplayLayer()
    private let window: NSWindow

    var options: [String: String] {
        func address(_ layer: CALayer) -> String {
            String(Int(bitPattern: Unmanaged.passUnretained(layer).toOpaque()))
        }
        return [
            "vo": "avfoundation",
            "wid": address(video),
            "avfoundation-osd-layer": address(subtitles),
            "avfoundation-presentation": "host",
            "video-timing-offset": "0",
        ]
    }

    var picture: Data? {
        guard let b = video.sampleBufferRenderer.displayedPixelBuffer() else { return nil }

        CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(b, 0) else { return nil }

        return Data(bytes: base, count: CVPixelBufferGetBytesPerRowOfPlane(b, 0) * CVPixelBufferGetHeightOfPlane(b, 0))
    }

    /// The subtitle pixels on screen, or -1 without an image.
    var subtitlePixels: Int {
        guard let b = subtitles.sampleBufferRenderer.displayedPixelBuffer() else { return -1 }

        CVPixelBufferLockBaseAddress(b, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(b)?.assumingMemoryBound(to: UInt8.self) else { return -1 }

        let stride = CVPixelBufferGetBytesPerRow(b)
        var n = 0
        for y in 0 ..< CVPixelBufferGetHeight(b) {
            for x in 0 ..< CVPixelBufferGetWidth(b) where base[y * stride + x * 4 + 3] > 0 { n += 1 }
        }
        return n
    }

    init() {
        _ = NSApplication.shared
        if NSApplication.shared.activationPolicy() == .prohibited {
            NSApplication.shared.setActivationPolicy(.accessory)
        }
        let frame = CGRect(x: 0, y: 0, width: 320, height: 180)
        window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        let view = NSView(frame: frame)
        view.wantsLayer = true
        for layer in [video, subtitles] {
            layer.frame = frame
            view.layer?.addSublayer(layer)
        }
        window.contentView = view
        window.level = .floating
        window.center()
        window.orderFrontRegardless()
    }

    func session(options: [String: String]) throws -> NativePlaybackSession {
        try NativePlaybackSession(options: self.options.merging(options) { _, new in new })
    }

    func close() {
        window.orderOut(nil)
    }
}
#endif

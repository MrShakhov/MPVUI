import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing
import VideoToolbox

/// Seeks onto keyframes that aren't IDR pictures, compared with software decoding.
/// The test files have a keyframe every second and an IDR only at 0 and 8 seconds.
/// One of them marks its recovery points with SEI, the other doesn't. Two threads is the Metal default.
@Suite(
    .tags(.integration, .nativePatch),
    .serialized,
    .enabled(if: VTIsHardwareDecodeSupported(kCMVideoCodecType_H264), "Requires a hardware H.264 decoder.")
)
@MainActor
struct MPVHardwareDecodingSeekTests {

    private static let frameDuration = 1.0 / 24

    @Test(arguments: ["video-h264-open-gop.mkv", "video-h264-open-gop-no-sei.mkv"], [1, 2, 4])
    func `frames after a seek don't use references from before it`(file: String, threads: Int) async throws {
        let hardware = try await session(hwdec: "videotoolbox-copy", file: file, threads: threads)
        defer { hardware.close() }
        let software = try await session(hwdec: "no", file: file)
        defer { software.close() }

        for target in [2.5, 3.25, 6.25, 2.0, 5.25, 3.0, 9.25, 2.25, 7.25, 4.25, 10.25, 1.25] {
            try await expectSamePicture(hardware, software, at: target)
            #expect(hardware.property("hwdec-current")?.stringValue == "videotoolbox-copy")
        }
    }

    @Test
    func `a decoder that can't start at the seek's keyframe is replaced until the next IDR`() async throws {
        let failure = try VideoToolboxFailure()
        defer { failure.remove() }
        let hardware = try await session(hwdec: "videotoolbox-copy")
        defer { hardware.close() }
        let software = try await session(hwdec: "no")
        defer { software.close() }

        #expect(hardware.property("hwdec-current")?.stringValue == "videotoolbox-copy")

        // The keyframe itself, then a frame that needs it.
        for target in [5.0, 6.25] {
            try await expectSamePicture(hardware, software, at: target)
            #expect(hardware.property("hwdec-current")?.stringValue == "no")
        }

        #expect(failure.rejectedFrames > 0)

        // Frame by frame across the IDR at 8 seconds: no frame is missing or incomplete.
        let rejected = failure.rejectedFrames
        try await expectSamePicture(hardware, software, at: 7.75)

        for step in 1 ... 18 {
            let time = 7.75 + Double(step) * Self.frameDuration

            for session in [hardware, software] {
                try session.command(["frame-step"])
                try await eventually("frame \(step) after 7.75") {
                    abs((session.property("time-pos")?.doubleValue ?? 0) - time) < Self.frameDuration / 2
                        && session.property("pause")?.boolValue == true
                }
            }

            #expect(try difference(hardware, software) < 1, "The picture at \(time) is broken")
        }

        #expect(hardware.property("hwdec-current")?.stringValue == "videotoolbox-copy")
        #expect(failure.rejectedFrames == rejected)
    }

    private func session(hwdec: String, file: String = "video-h264-open-gop.mkv", threads: Int = 1) async throws -> NativePlaybackSession {
        let session = try NativePlaybackSession(options: ["hwdec": hwdec, "hwdec-threads": String(threads)])

        do {
            try await session.load(TestPaths.testMedia(file))
        } catch {
            session.close()
            throw error
        }

        return session
    }

    private func expectSamePicture(_ hardware: NativePlaybackSession, _ software: NativePlaybackSession, at target: Double) async throws {
        try await seek(hardware, to: target)
        try await seek(software, to: target)

        let landed = try #require(hardware.property("time-pos")?.doubleValue)
        #expect(abs(landed - target) < Self.frameDuration, "A seek to \(target) landed at \(landed)")
        #expect(try difference(hardware, software) < 1, "The picture at \(target) is broken")
    }

    private func seek(_ session: NativePlaybackSession, to target: Double) async throws {
        while session.consumePlaybackRestart() {}
        try session.command(["seek", String(target), "absolute+exact"])
        try await eventually("seek to \(target)") { session.consumePlaybackRestart() }
    }

    /// The mean difference of the two pictures' samples, 0 to 255.
    private func difference(_ first: NativePlaybackSession, _ second: NativePlaybackSession) throws -> Double {
        let pictures = try [first, second].map { session in
            let frame = try #require(try session.command(["screenshot-raw", "video", "rgba"])?.mapValue)

            guard case let .data(pixels) = frame["data"] else {
                throw CocoaError(.featureUnsupported)
            }

            return pixels
        }
        try #require(pictures[0].count == pictures[1].count && !pictures[0].isEmpty)

        let total = zip(pictures[0], pictures[1]).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
        return Double(total) / Double(pictures[0].count)
    }
}

import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.integration), .serialized)
@MainActor
struct MPVDolbyDecodingTests {

    /// A Dolby decoder brings dialogue to -31 dBFS by the level the stream declares.
    @Test(arguments: ["ac3", "eac3"])
    func `decoded Dolby audio follows its dialogue level`(codec: String) async throws {
        let reference = try await peak(of: "audio-\(codec)-dialnorm-31.mka")
        let loud = try await peak(of: "audio-\(codec)-dialnorm-15.mka")
        #expect(reference > 0.01)
        #expect(abs(20 * log10(loud / reference) + 16) < 0.5)
    }

    private func peak(of fixture: String) async throws -> Double {
        let output = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: output) }
        let session = try NativePlaybackSession(options: [
            "ao": "pcm",
            "ao-pcm-file": output.path,
            "ao-pcm-waveheader": "no",
            "audio": "auto",
            "audio-format": "float",
            "keep-open": "no",
            "pause": "no",
        ])
        do {
            defer { session.close() }
            try session.command(["loadfile", TestPaths.testMedia(fixture).path])
            try await eventually("\(fixture) is decoded") { session.consumeEndFileStatus() == 0 }
        }
        let samples = try Data(contentsOf: output).withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
        return Double(samples.map(abs).max() ?? 0)
    }
}

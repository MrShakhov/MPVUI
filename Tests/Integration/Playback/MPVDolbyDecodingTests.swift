import Foundation
@testable import MPVCore
@testable import MPVUI
import Testing

@Suite(.tags(.integration), .serialized)
@MainActor
struct MPVDolbyDecodingTests {

    /// Containers don't tell whether E-AC-3 carries Atmos, so the first packet decides.
    @Test(arguments: [
        ("audio-eac3-atmos-flag.mka", "eac3-joc", "spdif-eac3"),
        ("audio-eac3-5.1.mka", "eac3-joc", "floatp"),
        ("audio-ac3-5.1.mka", "eac3-joc", "floatp"),
        ("audio-eac3-5.1.mka", "eac3-joc,eac3", "spdif-eac3"),
        ("audio-eac3-atmos-flag.mka", "", "floatp"),
    ])
    func `only Atmos passes through`(fixture: String, codecs: String, format: String) async throws {
        let session = try NativePlaybackSession(options: ["audio": "auto", "audio-spdif": codecs])
        defer { session.close() }
        try session.command(["loadfile", TestPaths.testMedia(fixture).path])
        try await eventually("audio is ready") { session.property("audio-pts")?.doubleValue != nil }
        #expect(session.property("audio-params/format")?.stringValue == format)
        // The packet that decided plays too.
        #expect(try abs(#require(session.property("audio-pts")?.doubleValue)) < 0.01)

        try session.command(["seek", "3", "absolute+exact"])
        try session.command(["set", "pause", "no"])
        try await eventually("audio plays after a seek") { (session.property("audio-pts")?.doubleValue ?? 0) > 3.2 }
        #expect(session.property("audio-params/format")?.stringValue == format)
    }

    /// Nothing can be told from a packet that can't be decoded, so the next one decides.
    @Test(arguments: [("audio-eac3-atmos-flag.mka", "spdif-eac3"), ("audio-eac3-5.1.mka", "floatp")])
    func `a damaged first packet leaves the choice to the next one`(fixture: String, format: String) async throws {
        var media = try Data(contentsOf: TestPaths.testMedia(fixture))
        let packet = try #require(media.range(of: Data([0x0B, 0x77])))
        media.resetBytes(in: packet.lowerBound ..< packet.lowerBound + 64)
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mka")
        defer { try? FileManager.default.removeItem(at: file) }
        try media.write(to: file)

        let session = try NativePlaybackSession(options: ["audio": "auto", "audio-spdif": "eac3-joc"])
        defer { session.close() }
        try session.command(["loadfile", file.path])
        try session.command(["set", "pause", "no"])
        try await eventually("audio plays") { (session.property("audio-pts")?.doubleValue ?? 0) > 0.3 }
        #expect(session.property("audio-params/format")?.stringValue == format)
    }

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

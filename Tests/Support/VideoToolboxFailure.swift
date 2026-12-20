import CoreMedia
import Darwin
import Foundation
import MachO
import Synchronization
import Testing
import VideoToolbox

/// Makes new VideoToolbox sessions in this process fail like an A10X Apple TV:
/// a session that starts at a picture other than an IDR returns an error for
/// every frame until the next IDR. The Mac's decoder accepts such a start.
///
/// Replaces libmpv's import of `VTDecompressionSessionDecodeFrame`, so the
/// library needs no test code. Call `remove()` from `defer`.
final class VideoToolboxFailure {

    private typealias DecodeFrame = @convention(c) (
        VTDecompressionSession,
        CMSampleBuffer,
        UInt32,
        UnsafeMutableRawPointer?,
        UnsafeMutablePointer<UInt32>?
    ) -> OSStatus

    private struct State {

        // Each session is retained, so a later one can't get its address.
        var started: Set<UInt> = []
        var rejected = 0
    }

    private static let state = Mutex(State())

    private static let decodeFrame: DecodeFrame = { session, sample, flags, refcon, info in
        let object = Unmanaged.passUnretained(session)
        let address = UInt(bitPattern: object.toOpaque())

        if !VideoToolboxFailure.state.withLock({ $0.started.contains(address) }) {
            guard VideoToolboxFailure.containsIDR(sample) else {
                VideoToolboxFailure.state.withLock { $0.rejected += 1 }
                return kVTVideoDecoderBadDataErr
            }

            _ = object.retain()
            VideoToolboxFailure.state.withLock { _ = $0.started.insert(address) }
        }

        return VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sample,
            flags: VTDecodeFrameFlags(rawValue: flags),
            frameRefcon: refcon,
            infoFlagsOut: info.map { UnsafeMutableRawPointer($0).assumingMemoryBound(to: VTDecodeInfoFlags.self) }
        )
    }

    private let slots: [UnsafeMutablePointer<UnsafeRawPointer?>]
    private let original: UnsafeRawPointer

    var rejectedFrames: Int {
        Self.state.withLock { $0.rejected }
    }

    init() throws {
        let symbol = try #require(dlsym(UnsafeMutableRawPointer(bitPattern: -2), "VTDecompressionSessionDecodeFrame"))
        original = UnsafeRawPointer(symbol)
        slots = try Self.imports(of: original)
        try #require(!slots.isEmpty, "Libmpv doesn't import VTDecompressionSessionDecodeFrame")
        Self.state.withLock { $0 = State() }
        try Self.write(unsafeBitCast(Self.decodeFrame, to: UnsafeRawPointer.self), to: slots)
    }

    private static func containsIDR(_ sample: CMSampleBuffer) -> Bool {
        guard let block = CMSampleBufferGetDataBuffer(sample) else { return false }

        var bytes = [UInt8](repeating: 0, count: CMBlockBufferGetDataLength(block))
        guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count, destination: &bytes) == noErr else {
            return false
        }

        // FFmpeg writes each NAL unit after a four-byte length.
        var position = 0

        while position + 4 < bytes.count {
            if bytes[position + 4] & 0x1F == 5 {
                return true
            }

            position += 4 + bytes[position ..< position + 4].reduce(0) { $0 << 8 | Int($1) }
        }

        return false
    }

    private static func imports(of function: UnsafeRawPointer) throws -> [UnsafeMutablePointer<UnsafeRawPointer?>] {
        let image = try #require((0 ..< _dyld_image_count()).first { index in
            _dyld_get_image_name(index).map { String(cString: $0).hasSuffix("/Libmpv") } ?? false
        })
        let header = try #require(_dyld_get_image_header(image))

        return try header.withMemoryRebound(to: mach_header_64.self, capacity: 1) { header in
            var size: UInt = 0
            let section = try #require(getsectiondata(header, "__DATA_CONST", "__got", &size))
            let count = Int(size) / MemoryLayout<UnsafeRawPointer?>.stride

            return section.withMemoryRebound(to: UnsafeRawPointer?.self, capacity: count) { table in
                (0 ..< count).filter { table[$0] == function }.map { table + $0 }
            }
        }
    }

    private static func write(_ function: UnsafeRawPointer, to slots: [UnsafeMutablePointer<UnsafeRawPointer?>]) throws {
        for slot in slots {
            let size = vm_size_t(MemoryLayout<UnsafeRawPointer?>.size)
            let status = vm_protect(
                mach_task_self_,
                vm_address_t(UInt(bitPattern: slot)),
                size,
                0,
                VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY
            )
            try #require(status == KERN_SUCCESS)
            slot.pointee = function
        }
    }

    func remove() {
        try? Self.write(original, to: slots)
        let started = Self.state.withLock { state in
            defer { state = State() }
            return state.started
        }

        for address in started {
            UnsafeRawPointer(bitPattern: address).map { Unmanaged<AnyObject>.fromOpaque($0).release() }
        }
    }
}

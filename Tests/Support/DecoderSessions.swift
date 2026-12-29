import Foundation
import MachO
import Synchronization
import VideoToolbox

/// Takes VideoToolbox's sessions from libmpv, as iOS does in the background.
enum DecoderSessions {

    private typealias Decode = @convention(c) (
        VTDecompressionSession,
        CMSampleBuffer,
        VTDecodeFrameFlags,
        UnsafeMutableRawPointer?,
        UnsafeMutablePointer<VTDecodeInfoFlags>?
    ) -> OSStatus

    /// Keeping the sessions keeps a new one from getting the address of a lost one.
    private struct State: @unchecked Sendable {

        var current: VTDecompressionSession?
        var lost: VTDecompressionSession?
        var isAllowed = true
    }

    private static let state = Mutex(State())

    private static let replacement: Decode = { session, sample, flags, context, result in
        let isLost = state.withLock { state in
            state.current = session
            return !state.isAllowed || state.lost === session
        }
        if isLost {
            VTDecompressionSessionInvalidate(session)
        }
        return VTDecompressionSessionDecodeFrame(session, sampleBuffer: sample, flags: flags, frameRefcon: context, infoFlagsOut: result)
    }

    /// Points libmpv's import of `VTDecompressionSessionDecodeFrame` at the replacement, for good.
    private static let isObserving: Bool = {
        guard let original = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "VTDecompressionSessionDecodeFrame") else { return false }

        for image in 0 ..< _dyld_image_count() {
            guard let name = _dyld_get_image_name(image),
                  String(cString: name).hasSuffix("/Libmpv"),
                  let header = _dyld_get_image_header(image)
            else { continue }

            for segment in ["__DATA_CONST", "__DATA"] {
                var size: UInt = 0
                let header = UnsafeRawPointer(header).assumingMemoryBound(to: mach_header_64.self)
                guard let section = getsectiondata(header, segment, "__got", &size) else { continue }

                let imports = UnsafeMutableRawPointer(section).assumingMemoryBound(to: UnsafeMutableRawPointer?.self)
                let count = Int(size) / MemoryLayout<UnsafeMutableRawPointer?>.stride
                for index in 0 ..< count where imports[index] == original {
                    let address = vm_address_t(UInt(bitPattern: imports + index))
                    let access = VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY
                    guard vm_protect(mach_task_self_, address, 8, 0, access) == KERN_SUCCESS else { return false }

                    imports[index] = unsafeBitCast(replacement, to: UnsafeMutableRawPointer.self)
                    return true
                }
            }
        }
        return false
    }()

    /// Starts to follow the sessions. Returns whether libmpv can be reached.
    static func observe() -> Bool {
        state.withLock { $0 = State() }
        return isObserving
    }

    /// The session that decoded last fails from now on. A new one works.
    static func loseCurrent() -> Bool {
        state.withLock { state in
            state.lost = state.current
            return state.lost != nil
        }
    }

    /// While `false`, every session fails with its first picture.
    static func allow(_ isAllowed: Bool) {
        state.withLock { $0.isAllowed = isAllowed }
    }
}

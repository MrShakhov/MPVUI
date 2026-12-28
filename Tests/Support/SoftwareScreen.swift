import Foundation
import Libmpv
import Testing

/// Draws a session's picture into memory, so that a test can see its subtitles and count how often it is drawn. The session
/// needs `vo=libmpv`. Close it before the session.
///
/// It draws when mpv asks for it, and only then: mpv puts the current subtitles on every picture that is drawn, so one
/// drawn for the test would show a line that mpv itself forgot to show.
final class SoftwareScreen: @unchecked Sendable {

    private static let width = 320
    private static let height = 180
    private static let stride = width * 4

    /// mpv calls it on a thread of its own and forbids calls back into it from here. A closure in `init` would belong to
    /// the main actor.
    private static let updateWanted: mpv_render_update_fn = { screen in
        guard let screen else { return }

        let target = Unmanaged<SoftwareScreen>.fromOpaque(screen).takeUnretainedValue()
        target.queue.async { target.update() }
    }

    /// Everything below is used on it only.
    private let queue = DispatchQueue(label: "SoftwareScreen")
    private let context: OpaquePointer
    private let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: stride * height, alignment: 64)
    private var drawn = 0

    /// How many times the picture was drawn.
    var drawings: Int {
        queue.sync { drawn }
    }

    /// The picture as it is now.
    var picture: Data {
        queue.sync { Data(buffer) }
    }

    @MainActor
    init(_ session: NativePlaybackSession) throws {
        buffer.initializeMemory(as: UInt8.self, repeating: 0)
        context = try session.withHandle { handle in
            try "sw".withCString { api in
                var parameters = [
                    mpv_render_param(type: MPV_RENDER_PARAM_API_TYPE, data: UnsafeMutableRawPointer(mutating: api)),
                    mpv_render_param(),
                ]
                var context: OpaquePointer?
                try #require(mpv_render_context_create(&context, handle, &parameters) >= 0)
                return try #require(context)
            }
        }
        mpv_render_context_set_update_callback(context, Self.updateWanted, Unmanaged.passUnretained(self).toOpaque())
    }

    func close() {
        mpv_render_context_set_update_callback(context, nil, nil)
        queue.sync {
            mpv_render_context_free(context)
            buffer.deallocate()
        }
    }

    private func update() {
        guard mpv_render_context_update(context) & UInt64(MPV_RENDER_UPDATE_FRAME.rawValue) != 0 else { return }

        var size = [Int32(Self.width), Int32(Self.height)]
        var stride = Self.stride
        "rgb0".withCString { format in
            size.withUnsafeMutableBytes { size in
                withUnsafeMutablePointer(to: &stride) { stride in
                    var parameters = [
                        mpv_render_param(type: MPV_RENDER_PARAM_SW_SIZE, data: size.baseAddress),
                        mpv_render_param(type: MPV_RENDER_PARAM_SW_FORMAT, data: UnsafeMutableRawPointer(mutating: format)),
                        mpv_render_param(type: MPV_RENDER_PARAM_SW_STRIDE, data: stride),
                        mpv_render_param(type: MPV_RENDER_PARAM_SW_POINTER, data: buffer.baseAddress),
                        mpv_render_param(),
                    ]
                    mpv_render_context_render(context, &parameters)
                }
            }
        }
        drawn += 1
    }
}

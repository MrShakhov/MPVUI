import Foundation
import Libmpv
import Testing

/// Draws a session's picture into memory, so that a test can see its subtitles and count how often it is drawn. The session
/// needs `vo=libmpv`. Close it before the session.
@MainActor
final class SoftwareScreen {

    private static let width = 320
    private static let height = 180
    private static let stride = width * 4

    /// How many times the picture was drawn, as far as `update()` was called.
    private(set) var drawings = 0

    private let context: OpaquePointer
    private let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: stride * height, alignment: 64)

    /// The picture as it is now.
    var picture: Data {
        update()
        return Data(buffer)
    }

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
    }

    func close() {
        mpv_render_context_free(context)
        buffer.deallocate()
    }

    /// Draws what mpv wants to have drawn.
    func update() {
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
        drawings += 1
    }
}

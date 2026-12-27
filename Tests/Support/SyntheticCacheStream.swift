import Foundation
import Libmpv

/// Supplies seekable test media with optional controlled read throughput.
final class SyntheticCacheStream: @unchecked Sendable {

    static let bytesPerSecond: Int64 = 384_000 * 8 * 4
    // The raw audio demuxer emits one eighth of a second per packet.
    static let packetBytes = bytesPerSecond / 8
    static let open: mpv_stream_cb_open_ro_fn = { context, _, info in
        guard let context, let info else { return -1 }

        info.pointee.cookie = context
        info.pointee.read_fn = { context, buffer, count in
            guard let context, let buffer else { return -1 }

            return Unmanaged<SyntheticCacheStream>.fromOpaque(context).takeUnretainedValue().read(buffer, count: count)
        }
        if Unmanaged<SyntheticCacheStream>.fromOpaque(context).takeUnretainedValue().isSeekable {
            info.pointee.seek_fn = { context, offset in
                guard let context else { return -1 }

                return Unmanaged<SyntheticCacheStream>.fromOpaque(context).takeUnretainedValue().seek(offset)
            }
        }
        info.pointee.size_fn = { context in
            guard let context else { return -1 }

            return Unmanaged<SyntheticCacheStream>.fromOpaque(context).takeUnretainedValue().length
        }
        info.pointee.close_fn = { _ in }
        info.pointee.cancel_fn = { context in
            guard let context else { return }

            Unmanaged<SyntheticCacheStream>.fromOpaque(context).takeUnretainedValue().release()
        }
        return 0
    }

    private let length: Int64
    private let contents: Data?
    private var deliveryBytesPerSecond: Double?
    private var rests = false
    private let isSeekable: Bool
    private let lock = NSCondition()
    private var position: Int64 = 0
    private var limit: Int64?
    private var waiting = false
    /// In seconds, since the last seek or rest.
    private var delivery = 0.0

    /// Whether a read waits for data from the held offset on.
    var isWaiting: Bool {
        lock.lock()
        defer { lock.unlock() }
        return waiting
    }

    init(length: Int64 = SyntheticCacheStream.bytesPerSecond * 60, deliveryBytesPerSecond: Double? = nil) {
        self.length = length
        self.deliveryBytesPerSecond = deliveryBytesPerSecond
        isSeekable = true
        contents = nil
    }

    init(contents: Data, deliveryBytesPerSecond: Double? = nil, isSeekable: Bool = true) {
        self.isSeekable = isSeekable
        self.contents = contents
        length = Int64(contents.count)
        self.deliveryBytesPerSecond = deliveryBytesPerSecond
    }

    /// Delivers nothing from this offset on until a later `hold(at:)` or `release()`. Closing the session releases it too.
    func hold(at offset: Int64) {
        lock.lock()
        defer { lock.unlock() }
        limit = offset
        lock.broadcast()
    }

    /// From now on delivers at this rate, and nothing for a second after every two.
    func deliverUnevenly(bytesPerSecond: Double) {
        lock.lock()
        defer { lock.unlock() }
        deliveryBytesPerSecond = bytesPerSecond
        rests = true
    }

    func release() {
        lock.lock()
        defer { lock.unlock() }
        limit = nil
        lock.broadcast()
    }

    private func read(_ buffer: UnsafeMutablePointer<CChar>, count: UInt64) -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        while let limit, position >= limit {
            waiting = true
            lock.wait()
        }
        waiting = false
        let requested = min(count, deliveryBytesPerSecond == nil ? UInt64(Int.max) : 8192)
        let amount = min(min(length, limit ?? length) - position, Int64(requested))
        if let deliveryBytesPerSecond {
            let time = Double(amount) / deliveryBytesPerSecond
            delivery += time
            let isRestDue = rests && delivery >= 2
            Thread.sleep(forTimeInterval: isRestDue ? time + 1 : time)
            if isRestDue {
                delivery = 0
            }
        }
        if let contents {
            let start = contents.startIndex + Int(position)
            let output = UnsafeMutableRawBufferPointer(start: buffer, count: Int(amount))
            _ = contents.copyBytes(to: output, from: start ..< start + output.count)
        } else {
            memset(buffer, 0, Int(amount))
        }
        position += amount
        return amount
    }

    private func seek(_ offset: Int64) -> Int64 {
        lock.lock()
        defer { lock.unlock() }
        guard (0 ... length).contains(offset) else { return -1 }

        position = offset
        delivery = 0
        return offset
    }
}

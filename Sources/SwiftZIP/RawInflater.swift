import Foundation
import CZlib

/// Inflates raw DEFLATE streams that sit inside a larger buffer, and reports how much of the
/// buffer each one used.
///
/// A gzip member's trailer follows its DEFLATE stream, which does not declare its own length,
/// so the decoder has to say where it stopped. One instance serves every member of a file: the
/// zlib state and the output chunk are reset rather than allocated again, so a file of many tiny
/// members costs time in proportion to its size.
///
/// Not `Sendable`: it is created and used inside one call.
final class RawInflater {
    /// Bytes inflated per pass.
    private static let chunkSize = 256 * 1024

    /// Bytes offered to zlib at a time, which counts them in a 32-bit `uInt`.
    private static let inputSpan = 1 << 30

    /// Heap storage, because zlib keeps the stream's address and rejects a moved stream.
    private let stream = UnsafeMutablePointer<z_stream>.allocate(capacity: 1)
    private var chunk = [UInt8](repeating: 0, count: chunkSize)

    init() throws {
        stream.initialize(to: z_stream())
        let status = inflateInit2_(stream, -15, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard status == Z_OK else {
            stream.deinitialize(count: 1)
            stream.deallocate()
            throw ZIPError.decompressionFailed("zlib inflateInit2 failed: \(status)")
        }
    }

    deinit {
        inflateEnd(stream)
        stream.deinitialize(count: 1)
        stream.deallocate()
    }

    /// Inflates the stream that starts at `start` and appends its output to `output`.
    ///
    /// - Parameters:
    ///   - input: The buffer holding the stream. Bytes after the stream are left alone.
    ///   - start: Offset of the stream's first byte.
    ///   - output: Receives the inflated bytes.
    ///   - limit: The largest `output.count` accepted. Inflation stops one byte past it.
    /// - Returns: The number of input bytes the stream used.
    /// - Throws: ``ZIPError/truncated`` when the input ends inside the stream,
    ///   ``ZIPError/limitExceeded(_:value:maximum:)`` when `output` would pass `limit`, and
    ///   ``ZIPError/decompressionFailed(_:)`` when zlib rejects the data.
    func inflateStream(
        _ input: [UInt8], from start: Int, appendingTo output: inout Data, limit: UInt64
    ) throws -> Int {
        guard start >= 0, start <= input.count else { throw ZIPError.truncated }
        let reset = inflateReset(stream)
        guard reset == Z_OK else {
            throw ZIPError.decompressionFailed("zlib inflateReset failed: \(reset)")
        }

        return try input.withUnsafeBufferPointer { buffer -> Int in
            var offset = start
            var status = Z_OK
            repeat {
                let offered = min(Self.inputSpan, buffer.count - offset)
                let window = Self.outputWindow(produced: output.count, limit: limit)
                var consumed: uInt = 0
                var produced: uInt = 0
                // The shim passes both buffers as arguments and clears the stream's
                // fields before returning, so the stream keeps no address between passes.
                status = chunk.withUnsafeMutableBufferPointer { out -> Int32 in
                    swiftzip_inflate(
                        stream, buffer.baseAddress.map { $0 + offset }, uInt(offered),
                        out.baseAddress, uInt(window), &consumed, &produced, Z_NO_FLUSH)
                }
                offset += Int(consumed)

                guard status == Z_OK || status == Z_STREAM_END || status == Z_BUF_ERROR else {
                    throw ZIPError.decompressionFailed("zlib inflate failed: \(status)")
                }
                if produced > 0 { output.append(contentsOf: chunk[0..<Int(produced)]) }
                guard UInt64(output.count) <= limit else {
                    throw ZIPError.limitExceeded(.entryUncompressedSize,
                                                 value: UInt64(output.count), maximum: limit)
                }
                // No progress and no more input to offer: the stream never finishes.
                guard status == Z_STREAM_END || consumed > 0 || produced > 0 else {
                    throw ZIPError.truncated
                }
            } while status != Z_STREAM_END
            return offset - start
        }
    }

    /// A full chunk while the limit is far off; near it, one byte more than the limit allows.
    private static func outputWindow(produced: Int, limit: UInt64) -> Int {
        let room = limit - UInt64(produced)
        guard let roomInt = Int(exactly: room) else { return chunkSize }
        return min(roomInt, chunkSize - 1) + 1
    }
}

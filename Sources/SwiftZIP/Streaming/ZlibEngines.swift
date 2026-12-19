import Foundation
import CZlib

/// Bytes produced or consumed by one pass, at most this many.
let zlibPassSize = 256 * 1024

/// Heap storage for a `z_stream`, because zlib keeps the stream's address.
///
/// Not `Sendable`: each engine belongs to one call or one iterator.
final class InflateEngine {
    private let stream = UnsafeMutablePointer<z_stream>.allocate(capacity: 1)
    private var chunk = [UInt8](repeating: 0, count: zlibPassSize)

    /// Creates a raw DEFLATE decoder.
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

    /// Prepares for the next DEFLATE stream.
    func reset() throws {
        let status = inflateReset(stream)
        guard status == Z_OK else {
            throw ZIPError.decompressionFailed("zlib inflateReset failed: \(status)")
        }
    }

    /// Runs one pass over `input[range]`.
    ///
    /// - Parameters:
    ///   - room: The most bytes this pass may produce; capped at one pass.
    /// - Returns: Input bytes used, the output, and whether the DEFLATE stream ended.
    func step(
        _ input: [UInt8], range: Range<Int>, room: Int
    ) throws -> (consumed: Int, output: ArraySlice<UInt8>, ended: Bool) {
        let window = max(1, min(room, zlibPassSize))
        let offered = min(range.count, 1 << 30)
        var pass = swiftzip_pass()
        input.withUnsafeBufferPointer { source in
            pass = chunk.withUnsafeMutableBufferPointer { out -> swiftzip_pass in
                swiftzip_inflate(
                    stream, source.baseAddress.map { $0 + range.lowerBound }, uInt(offered),
                    out.baseAddress, uInt(window), Z_NO_FLUSH)
            }
        }
        let status = pass.status
        guard status == Z_OK || status == Z_STREAM_END || status == Z_BUF_ERROR else {
            throw ZIPError.decompressionFailed("zlib inflate failed: \(status)")
        }
        return (Int(pass.consumed), chunk[0..<Int(pass.produced)], status == Z_STREAM_END)
    }
}

/// A raw DEFLATE encoder that keeps its state between chunks.
///
/// Not `Sendable`: each engine belongs to one writer or one iterator.
final class DeflateEngine {
    private let stream = UnsafeMutablePointer<z_stream>.allocate(capacity: 1)
    private var chunk = [UInt8](repeating: 0, count: zlibPassSize)

    init(level: CompressionLevel) throws {
        stream.initialize(to: z_stream())
        let status = deflateInit2_(
            stream, Int32(level.rawValue), Z_DEFLATED, -15, 8, Z_DEFAULT_STRATEGY,
            ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard status == Z_OK else {
            stream.deinitialize(count: 1)
            stream.deallocate()
            throw ZIPError.decompressionFailed("zlib deflateInit2 failed: \(status)")
        }
    }

    deinit {
        deflateEnd(stream)
        stream.deinitialize(count: 1)
        stream.deallocate()
    }

    /// Compresses all of `input`, ending the stream when `finish` is true.
    func compress(_ input: [UInt8], finish: Bool) throws -> Data {
        var output = Data()
        var offset = 0
        var done = false
        while !done {
            let offered = min(input.count - offset, 1 << 30)
            let isLast = offset + offered == input.count
            let flush = finish && isLast ? Z_FINISH : Z_NO_FLUSH
            var pass = swiftzip_pass()
            input.withUnsafeBufferPointer { source in
                pass = chunk.withUnsafeMutableBufferPointer { out -> swiftzip_pass in
                    swiftzip_deflate(
                        stream, source.baseAddress.map { $0 + offset }, uInt(offered),
                        out.baseAddress, uInt(out.count), flush)
                }
            }
            let status = pass.status
            guard status == Z_OK || status == Z_STREAM_END || status == Z_BUF_ERROR else {
                throw ZIPError.decompressionFailed("zlib deflate failed: \(status)")
            }
            output.append(contentsOf: chunk[0..<Int(pass.produced)])
            offset += Int(pass.consumed)
            // A pass that leaves room in the output has nothing more pending.
            done = finish
                ? status == Z_STREAM_END
                : offset == input.count && Int(pass.produced) < chunk.count
        }
        return output
    }
}

/// A running CRC-32, using zlib's implementation.
struct RunningCRC {
    private(set) var value: UInt32 = 0

    mutating func update(_ bytes: ArraySlice<UInt8>) {
        let current = uLong(value)
        value = bytes.withUnsafeBufferPointer { buffer -> UInt32 in
            var crc = current
            var offset = 0
            while offset < buffer.count, let base = buffer.baseAddress {
                let count = min(buffer.count - offset, 1 << 30)
                crc = crc32(crc, base + offset, uInt(count))
                offset += count
            }
            return UInt32(truncatingIfNeeded: crc)
        }
    }
}

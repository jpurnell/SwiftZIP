import Foundation
import CZlib

extension GzipMember {

    /// The largest span handed to zlib in one call. zlib counts in 32-bit `uInt`; a gibibyte
    /// leaves headroom under 4 GiB on every platform.
    static let maxZlibSpan = 1 << 30

    /// Compresses `data` into one gzip member (RFC 1952).
    ///
    /// The member is `1f 8b 08 00 00 00 00 00 XFL FF`, a raw DEFLATE stream, then the CRC-32
    /// and the length of `data`, both little-endian. `GzipMember/decompress(_:limit:)` and
    /// the system `gunzip` read it.
    ///
    /// ## Deterministic output
    ///
    /// Nothing in the header varies per call, so the same `data` and `level` give the same
    /// bytes, which is what a cache key or a test fixture needs:
    ///
    /// - FLG is 0: no file name, comment, extra field, or header CRC.
    /// - MTIME is 0, which RFC 1952 defines as "no time stamp is available".
    /// - XFL records the effort, as the RFC defines it: 2 for ``CompressionLevel/best``,
    ///   4 for ``CompressionLevel/fastest``, and 0 otherwise.
    /// - OS is 255 ("unknown"), so the bytes do not depend on the host that wrote them.
    ///
    /// "Same bytes" holds for one zlib build. This function always compresses with the
    /// system zlib, never the Apple Compression framework, so Linux and Apple platforms run
    /// the same code; two builds of zlib may still emit different, equally valid, DEFLATE
    /// streams for one input.
    ///
    /// ## Cost
    ///
    /// Memory is the caller's `data` (never copied; zlib reads it in place), about 256 KB of
    /// zlib state, and one output buffer sized to zlib's worst case for the input, which is
    /// the input size plus a fraction of a percent. Only the pages zlib writes are touched,
    /// and the buffer is trimmed to the result before it is returned, so a compressible
    /// 10 MiB input holds roughly the compressed size, not 10 MiB. Peak memory is therefore
    /// about the input size plus the compressed size.
    ///
    /// ## Inputs over 4 GiB
    ///
    /// The input is fed to zlib in spans of at most 1 GiB, so there is no size limit beyond
    /// memory. The trailing length field is 32 bits, so RFC 1952 defines it as the size
    /// *modulo 2^32*. A member made from more than 4 GiB therefore carries a wrapped
    /// length, and a reader that trusts that field to size its buffer (as
    /// ``GzipMember/decompress(_:limit:)`` does) will refuse it or mis-size it; its CRC-32
    /// still covers every byte.
    ///
    /// ```swift
    /// import Foundation
    /// import SwiftZIP
    ///
    /// let json = Data(#"{"findings":[{"id":1,"severity":"error"}]}"#.utf8)
    /// let body = try GzipMember.compress(json)          // serve with Content-Encoding: gzip
    /// let again = try GzipMember.decompress(body)
    /// print(again == json)
    /// ```
    ///
    /// - Parameters:
    ///   - data: The bytes to compress. May be empty, which gives a valid 20-byte member.
    ///   - level: The effort. Defaults to ``CompressionLevel/normal``.
    /// - Returns: One gzip member.
    /// - Throws: ``ZIPError/decompressionFailed(_:)`` if zlib cannot be initialised or
    ///   reports an error, or if the output buffer cannot be allocated. (The case is named
    ///   for the reader; it is the package's one error for a DEFLATE failure in either
    ///   direction.)
    public static func compress(
        _ data: Data,
        level: CompressionLevel = .normal
    ) throws -> Data {
        try compress(data, level: level, chunkSize: maxZlibSpan)
    }

    /// The ISIZE field for an input of `count` bytes: the length modulo 2^32 (RFC 1952).
    static func isizeField(forByteCount count: UInt64) -> UInt32 {
        UInt32(truncatingIfNeeded: count)
    }

    /// The XFL header byte for a level: 2 slowest/best, 4 fastest, 0 otherwise (RFC 1952).
    private static func extraFlags(for level: CompressionLevel) -> UInt8 {
        switch level {
        case .best: return 2
        case .fastest: return 4
        case .fast, .normal: return 0
        }
    }

    /// Compresses with an explicit span, so tests can drive the multi-span path that inputs
    /// over 1 GiB take without allocating them.
    static func compress(
        _ data: Data,
        level: CompressionLevel,
        chunkSize: Int
    ) throws -> Data {
        guard chunkSize > 0, uInt(exactly: chunkSize) != nil else {
            throw ZIPError.decompressionFailed("invalid zlib span \(chunkSize)")
        }
        let headerSize = 10
        let trailerSize = 8

        var stream = z_stream()
        let initResult = deflateInit2_(
            &stream,
            Int32(level.rawValue),
            Z_DEFLATED,
            -15, // raw DEFLATE: the gzip header and trailer are written here, not by zlib
            8,   // default memory level
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initResult == Z_OK else {
            throw ZIPError.decompressionFailed("zlib deflateInit2 failed: \(initResult)")
        }
        defer { deflateEnd(&stream) }

        guard let inputCount = uLong(exactly: data.count),
              let bound = Int(exactly: deflateBound(&stream, inputCount)) else {
            throw ZIPError.decompressionFailed("input of \(data.count) bytes is too large")
        }
        let (withHeader, overflowHeader) = bound.addingReportingOverflow(headerSize)
        let (capacity, overflowTrailer) = withHeader.addingReportingOverflow(trailerSize)
        guard !overflowHeader, !overflowTrailer else {
            throw ZIPError.decompressionFailed("input of \(data.count) bytes is too large")
        }

        // One malloc'd buffer of zlib's worst case. malloc rather than an array so the
        // untouched tail is never zero-filled (and so never resident), and so the result can
        // be handed to `Data` without a copy.
        guard let raw = malloc(capacity) else {
            throw ZIPError.decompressionFailed("could not allocate \(capacity) bytes")
        }
        var handedOff = false
        defer { if !handedOff { free(raw) } }
        let out = raw.assumingMemoryBound(to: UInt8.self)

        let header: [UInt8] = [0x1F, 0x8B, 0x08, 0x00, 0, 0, 0, 0, extraFlags(for: level), 0xFF]
        for (index, byte) in header.enumerated() { out[index] = byte }

        // zlib reads `next_in` and writes `next_out` during `deflate`, so every call is made
        // inside the closure that owns the input pointer (see the 0.8.1 fix to
        // `Deflate.compressWithZlib`). zlib does not write to its input; the pointer type is
        // mutable only because the C declaration predates `const`.
        let total: Int = try data.withUnsafeBytes { input -> Int in
            let base = input.baseAddress?.assumingMemoryBound(to: UInt8.self)
            let outputEnd = capacity - trailerSize
            var inOffset = 0
            var outOffset = headerSize
            var crc: UInt = 0

            var finished = false
            while !finished {
                let inChunk = min(chunkSize, data.count - inOffset)
                let outChunk = min(chunkSize, outputEnd - outOffset)
                guard outChunk > 0 else {
                    throw ZIPError.decompressionFailed("zlib output exceeded its own bound")
                }
                let source = base.map { UnsafeMutablePointer(mutating: $0 + inOffset) }
                stream.next_in = source
                stream.avail_in = uInt(inChunk)
                stream.next_out = out + outOffset
                stream.avail_out = uInt(outChunk)
                let isLast = inOffset + inChunk == data.count

                let status = CZlib.deflate(&stream, isLast ? Z_FINISH : Z_NO_FLUSH)

                let consumed = inChunk - Int(stream.avail_in)
                let produced = outChunk - Int(stream.avail_out)
                if consumed > 0 {
                    // Only the bytes zlib took: the rest are offered again on the next pass.
                    crc = crc32(crc, source, uInt(consumed))
                }
                inOffset += consumed
                outOffset += produced
                finished = status == Z_STREAM_END
                guard finished || ((status == Z_OK || status == Z_BUF_ERROR) && (consumed > 0 || produced > 0)) else {
                    throw ZIPError.decompressionFailed("zlib deflate failed: \(status)")
                }
            }
            guard inOffset == data.count else {
                throw ZIPError.decompressionFailed("zlib stopped after \(inOffset) of \(data.count) bytes")
            }
            // Trailer: CRC-32, then ISIZE; both little-endian.
            let crcField = UInt32(truncatingIfNeeded: crc)
            let sizeField = Self.isizeField(forByteCount: UInt64(data.count))
            for (index, byte) in Self.littleEndianBytes(crcField).enumerated() {
                out[outOffset + index] = byte
            }
            for (index, byte) in Self.littleEndianBytes(sizeField).enumerated() {
                out[outOffset + 4 + index] = byte
            }
            return outOffset + trailerSize
        }

        // Trim to the result so a cached member holds its own size. A failed shrink keeps
        // the larger, still valid, block.
        let trimmed = realloc(raw, total) ?? raw
        handedOff = true
        return Data(bytesNoCopy: trimmed, count: total, deallocator: .free)
    }

    private static func littleEndianBytes(_ value: UInt32) -> [UInt8] {
        [UInt8(truncatingIfNeeded: value), UInt8(truncatingIfNeeded: value >> 8),
         UInt8(truncatingIfNeeded: value >> 16), UInt8(truncatingIfNeeded: value >> 24)]
    }
}

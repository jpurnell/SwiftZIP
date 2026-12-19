import Foundation

/// Reads and writes gzip (RFC 1952).
///
/// Gzip is a single DEFLATE stream wrapped in a header and trailer — a different format
/// from the ZIP container this package is named for, but built from the same pieces:
/// this package's DEFLATE decoder decompresses the payload and its CRC-32 verifies it.
/// (Both are internal, so they are named here rather than linked.)
public enum GzipMember: Sendable {

    /// Whether these bytes begin a gzip member.
    public static func isGzip(_ data: Data) -> Bool {
        guard data.count >= 2 else { return false }
        let first = data.index(data.startIndex, offsetBy: 0)
        let second = data.index(data.startIndex, offsetBy: 1)
        return data[first] == 0x1F && data[second] == 0x8B
    }

    /// Decompresses a gzip file, verifying each member's CRC-32 and size.
    ///
    /// A gzip file is one or more members back to back (RFC 1952 section 2.2), as `cat a.gz
    /// b.gz` produces. Every member is read and their contents are returned joined.
    ///
    /// The input is treated as untrusted. Output is counted as it is produced, and inflation
    /// stops one byte past `limit`, whatever a member's ISIZE field claims.
    ///
    /// - Parameters:
    ///   - data: The complete gzip file.
    ///   - limit: The largest decompressed size accepted, in bytes, **across all members**.
    ///     Defaults to ``ZIPLimits/defaultMaxEntryUncompressedSize`` (1 GiB).
    /// - Returns: The decompressed bytes of every member, in order.
    /// - Throws: ``ZIPError/limitExceeded(_:value:maximum:)`` when the output passes `limit`,
    ///   ``ZIPError/invalidSignature`` when the input, or anything after a member, does not
    ///   begin with the gzip magic number,
    ///   ``ZIPError/malformedHeader`` for a bad header or a wrong ISIZE,
    ///   ``ZIPError/checksumMismatch(path:expected:actual:)`` — with a `nil` path, since a
    ///   member has none — and ``ZIPError`` for any other malformed shape. A failure in any
    ///   member fails the whole call: partial output is never returned.
    public static func decompress(
        _ data: Data,
        limit: UInt64 = ZIPLimits.defaultMaxEntryUncompressedSize
    ) throws -> Data {
        let bytes = [UInt8](data)
        let inflater = try RawInflater()
        var output = Data()
        var offset = 0

        repeat {
            let body = try bodyOffset(of: bytes, at: offset)
            let start = output.count
            let used = try inflater.inflateStream(
                bytes, from: body, appendingTo: &output, limit: limit)
            let trailer = body + used
            guard bytes.count - trailer >= 8 else { throw ZIPError.truncated }

            let member = output[(output.startIndex + start)...]
            let expectedCRC = littleEndian32(bytes, at: trailer)
            let actualCRC = CRC32.calculate(member)
            guard actualCRC == expectedCRC else {
                throw ZIPError.checksumMismatch(path: nil, expected: expectedCRC, actual: actualCRC)
            }
            // ISIZE is the member's size modulo 2^32.
            guard littleEndian32(bytes, at: trailer + 4) == UInt32(truncatingIfNeeded: member.count) else {
                throw ZIPError.malformedHeader
            }
            offset = trailer + 8
        } while offset < bytes.count

        return output
    }

    /// Checks the member header at `start` and returns the offset of its DEFLATE stream.
    private static func bodyOffset(of bytes: [UInt8], at start: Int) throws -> Int {
        // After a member, anything that is not another member is outside the format.
        if start > 0, bytes.count - start < 2 || bytes[start] != 0x1F || bytes[start + 1] != 0x8B {
            throw ZIPError.invalidSignature
        }
        guard bytes.count - start > 18 else { throw ZIPError.truncated }
        guard bytes[start] == 0x1F, bytes[start + 1] == 0x8B else { throw ZIPError.invalidSignature }
        guard bytes[start + 2] == 8 else {
            throw ZIPError.unsupportedCompressionMethod(UInt16(bytes[start + 2]))
        }

        let flags = bytes[start + 3]
        var offset = start + 10

        // FEXTRA: two-byte length, then that many bytes.
        if flags & 0x04 != 0 {
            guard offset + 1 < bytes.count else { throw ZIPError.malformedHeader }
            offset += 2 + (Int(bytes[offset]) | Int(bytes[offset + 1]) << 8)
        }
        // FNAME and FCOMMENT: NUL-terminated strings. `gzip -n` omits FNAME while a
        // plain `gzip` includes it, so a fixed 10-byte header reads some files and
        // silently misreads others.
        for mask in [UInt8(0x08), UInt8(0x10)] where flags & mask != 0 {
            while offset < bytes.count, bytes[offset] != 0 { offset += 1 }
            offset += 1
        }
        // FHCRC: two bytes.
        if flags & 0x02 != 0 { offset += 2 }
        guard offset < bytes.count - 8 else { throw ZIPError.malformedHeader }
        return offset
    }

    /// Reads a file, decompressing it only if it is a gzip member.
    ///
    /// Accepting both forms means a caller never has to ask which it has.
    ///
    /// - Parameters:
    ///   - url: The file to read.
    ///   - limit: The largest decompressed size accepted for a gzip member, in bytes.
    ///     A plain file is returned as read, unaffected by `limit`.
    /// - Returns: The file's bytes, decompressed if they were a gzip member.
    /// - Throws: Any error from reading the file, or from ``decompress(_:limit:)``.
    public static func read(
        contentsOf url: URL,
        limit: UInt64 = ZIPLimits.defaultMaxEntryUncompressedSize
    ) throws -> Data {
        let raw = try Data(contentsOf: url)
        return isGzip(raw) ? try decompress(raw, limit: limit) : raw
    }

    /// Four bytes from `offset`, which the caller has checked are present.
    private static func littleEndian32(_ bytes: [UInt8], at offset: Int) -> UInt32 {
        UInt32(bytes[offset]) | UInt32(bytes[offset + 1]) << 8
            | UInt32(bytes[offset + 2]) << 16 | UInt32(bytes[offset + 3]) << 24
    }
}

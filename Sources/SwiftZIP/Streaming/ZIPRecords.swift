import Foundation

/// The ZIP signatures and fixed sizes the streaming paths share.
enum ZIPFormat {
    static let localHeader: UInt32 = 0x04034B50
    static let descriptor: UInt32 = 0x08074B50
    static let centralHeader: UInt32 = 0x02014B50
    static let zip64End: UInt32 = 0x06064B50
    static let zip64Locator: UInt32 = 0x07064B50
    static let end: UInt32 = 0x06054B50
    static let localSize = 30
    static let centralSize = 46
    static let zip64EndSize = 56
    static let locatorSize = 20
    static let endSize = 22
    /// A 32-bit field holding this says the value is in the ZIP64 extra.
    static let overflow: UInt32 = 0xFFFF_FFFF
}

/// The fields of one extra-field area that the readers use.
struct ZIPExtra {
    var hasZip64 = false
    var uncompressedSize: UInt64?
    var compressedSize: UInt64?
    var localHeaderOffset: UInt64?
    var unixTime: Int32?

    /// Parses `bytes`; a 64-bit value is present only where the 32-bit field overflowed.
    init(_ bytes: [UInt8], uncompressed: UInt32, compressed: UInt32, offset: UInt32) {
        var queue = ByteQueue()
        queue.append(Data(bytes))
        while queue.count >= 4 {
            let tag = queue.uint16(0)
            let size = Int(queue.uint16(2))
            queue.consume(4)
            guard size <= queue.count else { break }
            if tag == 0x0001 {
                hasZip64 = true
                var at = 0
                func value(ifOverflowed field: UInt32) -> UInt64? {
                    guard field == ZIPFormat.overflow, at + 8 <= size else { return nil }
                    defer { at += 8 }
                    return queue.uint64(at)
                }
                uncompressedSize = value(ifOverflowed: uncompressed)
                compressedSize = value(ifOverflowed: compressed)
                localHeaderOffset = value(ifOverflowed: offset)
            } else if tag == 0x5455, size >= 5, queue[0] & 0x01 != 0 {
                unixTime = Int32(bitPattern: queue.uint32(1))
            }
            queue.consume(size)
        }
    }
}

/// One central directory record.
struct ZIPCentralRecord {
    let header: ZIPEntryHeader

    /// Takes the next record from `queue`, or returns `nil` when it has not all arrived.
    /// The caller has checked the signature.
    static func take(from queue: inout ByteQueue) throws -> ZIPCentralRecord? {
        guard queue.count >= ZIPFormat.centralSize else { return nil }
        let nameLength = Int(queue.uint16(28))
        let extraLength = Int(queue.uint16(30))
        let total = ZIPFormat.centralSize + nameLength + extraLength + Int(queue.uint16(32))
        guard queue.count >= total else { return nil }

        let madeBy = queue.uint16(4)
        let rawMethod = queue.uint16(10)
        guard let method = CompressionMethod(rawValue: rawMethod) else {
            throw ZIPError.unsupportedCompressionMethod(rawMethod)
        }
        let compressed = queue.uint32(20)
        let uncompressed = queue.uint32(24)
        let offset = queue.uint32(42)
        let attributes = queue.uint32(38)
        let body = queue.peek(total).dropFirst(ZIPFormat.centralSize)
        let extra = ZIPExtra(Array(body.dropFirst(nameLength).prefix(extraLength)),
                             uncompressed: uncompressed, compressed: compressed, offset: offset)
        let permissions = UInt16(truncatingIfNeeded: attributes >> 16) & 0o7777
        let date = extra.unixTime.map { Date(timeIntervalSince1970: TimeInterval($0)) }
            ?? DOSTime.decode(time: queue.uint16(12), date: queue.uint16(14))
        var header = ZIPEntryHeader(
            path: String(decoding: body.prefix(nameLength), as: UTF8.self),
            method: method, modificationDate: date,
            unixPermissions: madeBy >> 8 == 3 && permissions > 0 ? permissions : nil,
            crc32: queue.uint32(16),
            compressedSize: extra.compressedSize ?? UInt64(compressed),
            uncompressedSize: extra.uncompressedSize ?? UInt64(uncompressed))
        header.localHeaderOffset = extra.localHeaderOffset ?? UInt64(offset)
        queue.consume(total)
        return ZIPCentralRecord(header: header)
    }
}

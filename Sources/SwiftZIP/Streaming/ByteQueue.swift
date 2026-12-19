import Foundation

/// Bytes received and not yet parsed. Integers are read little-endian; callers check
/// ``count`` first.
struct ByteQueue {
    private(set) var storage: [UInt8] = []
    private(set) var head = 0

    var count: Int { storage.count - head }
    var isEmpty: Bool { count == 0 }

    mutating func append(_ data: Data) {
        // Drop what has been consumed once it is most of the buffer.
        if head > 0, head >= count {
            storage.removeFirst(head)
            head = 0
        }
        storage.append(contentsOf: data)
    }

    mutating func consume(_ length: Int) {
        head += max(0, min(length, count))
    }

    /// The first `length` queued bytes, without consuming them.
    func peek(_ length: Int) -> ArraySlice<UInt8> {
        storage[head..<head + max(0, min(length, count))]
    }

    /// The range of `storage` holding everything queued.
    var range: Range<Int> { head..<storage.count }

    subscript(offset: Int) -> UInt8 { storage[head + offset] }

    func uint16(_ offset: Int) -> UInt16 {
        UInt16(self[offset]) | UInt16(self[offset + 1]) << 8
    }

    func uint32(_ offset: Int) -> UInt32 {
        UInt32(uint16(offset)) | UInt32(uint16(offset + 2)) << 16
    }

    func uint64(_ offset: Int) -> UInt64 {
        UInt64(uint32(offset)) | UInt64(uint32(offset + 4)) << 32
    }
}

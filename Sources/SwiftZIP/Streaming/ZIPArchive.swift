import Foundation

/// A ZIP archive read where it lies: entries are listed from the central directory and each
/// is decompressed only when asked for, in pieces.
///
/// ```swift
/// func extractFirst(_ url: URL) async throws {
///     let archive = try await ZIPArchive(source: ZIPFileSource(url: url))
///     guard let first = archive.entries.first else { return }
///     for try await piece in archive.body(of: first) {
///         print(piece.count, "bytes of", first.path)
///     }
/// }
/// ```
public struct ZIPArchive: Sendable {
    /// Every entry, in central directory order.
    public let entries: [ZIPEntryHeader]

    private let source: any ZIPByteSource
    private let limits: ZIPLimits

    /// Reads the central directory of the archive in `source`.
    ///
    /// - Throws: ``ZIPError`` when the archive is malformed or has too many entries.
    public init(source: some ZIPByteSource, limits: ZIPLimits = .default) async throws {
        self.source = source
        self.limits = limits
        entries = try await Self.directory(of: source, limits: limits)
    }

    /// The contents of `entry`, read and decompressed as they are asked for.
    ///
    /// Sizes and CRC-32 are checked at the end, so treat the pieces as unverified until the
    /// sequence finishes without throwing. ``ZIPLimits/maxEntryUncompressedSize`` applies.
    public func body(of entry: ZIPEntryHeader) -> Body {
        Body(source: source, limits: limits, entry: entry)
    }

    // MARK: - Central directory

    private static func bytes(
        _ source: some ZIPByteSource, at offset: UInt64, count: Int
    ) async throws -> ByteQueue {
        let data = try await source.read(at: offset, count: count)
        guard data.count == count else { throw ZIPError.truncated }
        var queue = ByteQueue()
        queue.append(data)
        return queue
    }

    private static func directory(
        of source: some ZIPByteSource, limits: ZIPLimits
    ) async throws -> [ZIPEntryHeader] {
        let length = source.length
        guard length >= UInt64(ZIPFormat.endSize) else { throw ZIPError.truncated }
        // The end record is followed only by a comment of at most 65,535 bytes.
        let tailLength = Int(min(length, UInt64(ZIPFormat.endSize + 0xFFFF)))
        let tail = try await bytes(source, at: length - UInt64(tailLength), count: tailLength)
        var at = tailLength - ZIPFormat.endSize
        while at >= 0, tail.uint32(at) != ZIPFormat.end { at -= 1 }
        guard at >= 0 else { throw ZIPError.missingEndOfCentralDirectory }
        let endOffset = length - UInt64(tailLength - at)

        var count = UInt64(tail.uint16(at + 10))
        var offset = UInt64(tail.uint32(at + 16))
        if endOffset >= UInt64(ZIPFormat.locatorSize) {
            let locator = try await bytes(
                source, at: endOffset - UInt64(ZIPFormat.locatorSize), count: ZIPFormat.locatorSize)
            let record = locator.uint64(8)
            if locator.uint32(0) == ZIPFormat.zip64Locator, length >= UInt64(ZIPFormat.zip64EndSize),
               record <= length - UInt64(ZIPFormat.zip64EndSize) {
                let zip64 = try await bytes(source, at: record, count: ZIPFormat.zip64EndSize)
                if zip64.uint32(0) == ZIPFormat.zip64End {
                    count = zip64.uint64(32)
                    offset = zip64.uint64(48)
                }
            }
        }

        guard count <= UInt64(clamping: limits.maxEntryCount) else {
            throw ZIPError.limitExceeded(.entryCount, value: count,
                                         maximum: UInt64(clamping: limits.maxEntryCount))
        }
        guard offset <= endOffset else { throw ZIPError.truncated }

        var entries: [ZIPEntryHeader] = []
        var queue = ByteQueue()
        while UInt64(entries.count) < count {
            try Task.checkCancellation()
            if queue.count >= 4, queue.uint32(0) != ZIPFormat.centralHeader {
                throw ZIPError.invalidSignature
            }
            if let record = try ZIPCentralRecord.take(from: &queue) {
                entries.append(record.header)
                continue
            }
            let more = try await source.read(at: offset, count: 64 * 1024)
            guard !more.isEmpty else { throw ZIPError.truncated }
            offset += UInt64(more.count)
            queue.append(more)
        }
        return entries
    }

    // MARK: - Contents

    /// The contents of one entry.
    public struct Body: AsyncSequence, Sendable {
        /// Pieces of `Data`.
        public typealias Element = Data

        let source: any ZIPByteSource
        let limits: ZIPLimits
        let entry: ZIPEntryHeader

        /// Starts at the beginning of the entry.
        public func makeAsyncIterator() -> Iterator {
            Iterator(source: source, limits: limits, entry: entry)
        }

        /// Reads the entry a piece at a time.
        public struct Iterator: AsyncIteratorProtocol {
            let source: any ZIPByteSource
            let limits: ZIPLimits
            let entry: ZIPEntryHeader
            private var queue = ByteQueue()
            private var offset: UInt64 = 0
            private var remaining: UInt64 = 0
            private var produced: UInt64 = 0
            private var crc = RunningCRC()
            private var engine: InflateEngine?
            private var started = false
            private var finished = false

            init(source: any ZIPByteSource, limits: ZIPLimits, entry: ZIPEntryHeader) {
                self.source = source
                self.limits = limits
                self.entry = entry
            }

            /// The next piece of the contents, or `nil` when all have passed the checks.
            public mutating func next() async throws -> Data? {
                if !started { try await start() }
                while !finished {
                    try Task.checkCancellation()
                    if queue.isEmpty, remaining > 0 { try await fill() }
                    let piece = try advance()
                    if !piece.isEmpty { return piece }
                }
                return nil
            }

            private mutating func start() async throws {
                started = true
                guard let compressed = entry.compressedSize,
                      let size = entry.uncompressedSize else { throw ZIPError.malformedHeader }
                guard size <= limits.maxEntryUncompressedSize else {
                    throw ZIPError.limitExceeded(.entryUncompressedSize, value: size,
                                                 maximum: limits.maxEntryUncompressedSize)
                }
                let possible = entry.method == .stored
                    ? compressed == size : Deflate.canExpand(compressed, to: size)
                guard possible else { throw ZIPError.malformedHeader }
                let header = try await ZIPArchive.bytes(
                    source, at: entry.localHeaderOffset, count: ZIPFormat.localSize)
                guard header.uint32(0) == ZIPFormat.localHeader else { throw ZIPError.invalidSignature }
                let skip = ZIPFormat.localSize + Int(header.uint16(26)) + Int(header.uint16(28))
                let (begin, overflow) = entry.localHeaderOffset.addingReportingOverflow(UInt64(skip))
                guard !overflow, begin <= source.length, compressed <= source.length - begin else {
                    throw ZIPError.truncated
                }
                offset = begin
                remaining = compressed
                if entry.method == .deflated { engine = try InflateEngine() }
            }

            private mutating func fill() async throws {
                let data = try await source.read(at: offset, count: Int(Swift.min(remaining, 64 * 1024)))
                guard !data.isEmpty, UInt64(data.count) <= remaining else { throw ZIPError.truncated }
                offset += UInt64(data.count)
                remaining -= UInt64(data.count)
                queue.append(data)
            }

            /// Turns some of what is queued into output, and checks the entry at its end.
            private mutating func advance() throws -> Data {
                let size = entry.uncompressedSize ?? 0
                var piece = Data()
                var ended = false
                if let engine {
                    guard !queue.isEmpty else { throw ZIPError.malformedHeader }
                    let pass = try engine.step(queue.storage, range: queue.range,
                                               room: roomForPass(produced: produced, limit: size))
                    queue.consume(pass.consumed)
                    piece = Data(pass.output)
                    ended = pass.ended
                    guard ended || pass.consumed > 0 || !piece.isEmpty else { throw ZIPError.truncated }
                } else {
                    piece = Data(queue.peek(queue.count))
                    queue.consume(queue.count)
                    ended = remaining == 0
                }
                produced += UInt64(piece.count)
                crc.update([UInt8](piece)[...])
                guard produced <= size else { throw ZIPError.malformedHeader }
                if ended {
                    finished = true
                    guard produced == size, remaining == 0, queue.isEmpty else {
                        throw ZIPError.malformedHeader
                    }
                    let expected = entry.crc32 ?? 0
                    guard crc.value == expected else {
                        throw ZIPError.checksumMismatch(path: entry.path, expected: expected,
                                                        actual: crc.value)
                    }
                }
                return piece
            }
        }
    }
}

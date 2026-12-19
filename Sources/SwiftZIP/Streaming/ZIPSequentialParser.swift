import Foundation

/// The state of one forward-only read of a ZIP archive.
///
/// It holds at most one chunk and one header of the archive, plus one small record per entry
/// for the comparison with the central directory. Not `Sendable`: each belongs to one
/// iterator.
final class ZIPSequentialParser {
    enum Found {
        case start(ZIPEntryHeader)
        case data(Data)
        case end(ZIPEntryTrailer)
    }

    private enum State {
        case header, body, descriptor, central, zip64End, locator, endRecord, done
    }

    /// The entry being read.
    private struct Current {
        let header: ZIPEntryHeader
        let descriptor: Bool
        let zip64: Bool
        let offset: UInt64
        var crc = RunningCRC()
        var compressed: UInt64 = 0
        var uncompressed: UInt64 = 0
    }

    private var queue = ByteQueue()
    private var received: UInt64 = 0
    /// The last bytes received, as many as an end record takes.
    private var tail = ByteQueue()
    private var produced: UInt64 = 0
    private let limits: ZIPLimits
    private let verify: Bool
    private var state = State.header
    private var current: Current?
    private var engine: InflateEngine?
    /// Entries read, by local header offset, until the directory accounts for them.
    private var unmatched: [UInt64: ZIPEntryTrailer] = [:]
    private var methods: [UInt64: CompressionMethod] = [:]
    private var completed = 0
    private var directory: [ZIPEntryHeader] = []
    private var directoryStart: UInt64 = 0

    init(limits: ZIPLimits, verify: Bool) {
        self.limits = limits
        self.verify = verify
    }

    var progress: ZIPProgress {
        ZIPProgress(bytesRead: received - UInt64(queue.count), bytesProduced: produced,
                    entriesCompleted: completed)
    }

    /// Where the next unparsed byte sits in the archive.
    private var position: UInt64 { received - UInt64(queue.count) }

    func append(_ data: Data) {
        received += UInt64(data.count)
        queue.append(data)
        tail.append(data.suffix(ZIPFormat.endSize))
        tail.consume(tail.count - ZIPFormat.endSize)
    }

    /// What one move of the parser came to.
    private enum Move {
        case found(Found)
        case again
        case needInput
    }

    /// The next thing found, or `nil` when more input is needed.
    func step() throws -> Found? {
        var move = try advance()
        while case .again = move { move = try advance() }
        guard case .found(let found) = move else { return nil }
        return found
    }

    private func advance() throws -> Move {
        switch state {
        case .header:
            guard queue.count >= 4 else { return .needInput }
            let signature = queue.uint32(0)
            if signature == ZIPFormat.localHeader { return Self.move(try startEntry()) }
            guard signature == ZIPFormat.centralHeader || signature == ZIPFormat.zip64End
                    || signature == ZIPFormat.end else { throw ZIPError.invalidSignature }
            directoryStart = position
            state = .central
            return .again
        case .body:
            let before = queue.count
            if let found = try readBody() { return .found(found) }
            // Either the entry ended or nothing more can be done with what is queued.
            return state == .body && before == queue.count ? .needInput : .again
        case .descriptor:
            return Self.move(try readDescriptor())
        case .central:
            return try readCentral() ? .again : .needInput
        case .zip64End:
            return try skipZip64End() ? .again : .needInput
        case .locator:
            guard queue.count >= ZIPFormat.locatorSize else { return .needInput }
            guard queue.uint32(0) == ZIPFormat.zip64Locator else { throw ZIPError.invalidSignature }
            queue.consume(ZIPFormat.locatorSize)
            state = .endRecord
            return .again
        case .endRecord:
            return try readEndRecord() ? .again : .needInput
        case .done:
            guard queue.isEmpty else { throw ZIPError.invalidSignature }
            return .needInput
        }
    }

    private static func move(_ found: Found?) -> Move {
        found.map(Move.found) ?? .needInput
    }

    /// Called when the source has ended.
    func finish() throws -> ZIPDirectorySummary {
        if state == .body, let current, current.descriptor, current.header.method == .stored,
           endsWithEndRecord() {
            throw ZIPStreamError.unsignedDescriptorOnStoredEntry
        }
        guard state == .done else { throw ZIPError.truncated }
        return ZIPDirectorySummary(entries: directory)
    }

    /// Whether the input ended like a whole archive (one with no comment).
    private func endsWithEndRecord() -> Bool {
        tail.count == ZIPFormat.endSize && tail.uint32(0) == ZIPFormat.end
    }

    // MARK: - Entries

    private func startEntry() throws -> Found? {
        guard queue.count >= ZIPFormat.localSize else { return nil }
        let nameLength = Int(queue.uint16(26))
        let extraLength = Int(queue.uint16(28))
        let total = ZIPFormat.localSize + nameLength + extraLength
        guard queue.count >= total else { return nil }

        guard completed < limits.maxEntryCount else {
            throw ZIPError.limitExceeded(.entryCount, value: UInt64(completed) + 1,
                                         maximum: UInt64(clamping: limits.maxEntryCount))
        }
        let flags = queue.uint16(6)
        let rawMethod = queue.uint16(8)
        // Bit 0 marks an encrypted entry, which no method here can read.
        guard flags & 0x0001 == 0, let method = CompressionMethod(rawValue: rawMethod) else {
            throw ZIPError.unsupportedCompressionMethod(rawMethod)
        }
        let descriptor = flags & 0x0008 != 0
        let compressed = queue.uint32(18)
        let uncompressed = queue.uint32(22)
        let body = queue.peek(total).dropFirst(ZIPFormat.localSize)
        let extra = ZIPExtra(Array(body.dropFirst(nameLength)), uncompressed: uncompressed,
                             compressed: compressed, offset: 0)
        let header = ZIPEntryHeader(
            path: String(decoding: body.prefix(nameLength), as: UTF8.self),
            method: method,
            modificationDate: extra.unixTime.map { Date(timeIntervalSince1970: TimeInterval($0)) }
                ?? DOSTime.decode(time: queue.uint16(10), date: queue.uint16(12)),
            crc32: descriptor ? nil : queue.uint32(14),
            compressedSize: descriptor ? nil : extra.compressedSize ?? UInt64(compressed),
            uncompressedSize: descriptor ? nil : extra.uncompressedSize ?? UInt64(uncompressed))
        try checkDeclared(header)

        current = Current(header: header, descriptor: descriptor, zip64: extra.hasZip64,
                          offset: position)
        queue.consume(total)
        if method == .deflated {
            if let engine {
                try engine.reset()
            } else {
                engine = try InflateEngine()
            }
        }
        state = .body
        return .start(header)
    }

    /// Refuses declared sizes before any of the entry is produced.
    private func checkDeclared(_ header: ZIPEntryHeader) throws {
        guard let compressed = header.compressedSize,
              let uncompressed = header.uncompressedSize else { return }
        try checkSize(uncompressed)
        let possible = header.method == .stored
            ? compressed == uncompressed
            : Deflate.canExpand(compressed, to: uncompressed)
        guard possible else { throw ZIPError.malformedHeader }
    }

    /// Holds one entry's size, and the running total with it, to the limits.
    private func checkSize(_ entrySize: UInt64) throws {
        guard entrySize <= limits.maxEntryUncompressedSize else {
            throw ZIPError.limitExceeded(.entryUncompressedSize, value: entrySize,
                                         maximum: limits.maxEntryUncompressedSize)
        }
        let before = produced - (current?.uncompressed ?? 0)
        let (total, overflow) = before.addingReportingOverflow(entrySize)
        guard !overflow, total <= limits.maxTotalUncompressedSize else {
            throw ZIPError.limitExceeded(.totalUncompressedSize,
                                         value: overflow ? UInt64.max : total,
                                         maximum: limits.maxTotalUncompressedSize)
        }
    }

    private func readBody() throws -> Found? {
        guard let entry = current else { throw ZIPError.malformedHeader }
        switch entry.header.method {
        case .deflated:
            return try inflateBody(entry)
        case .stored:
            guard let size = entry.header.compressedSize else { return try scanStored(entry) }
            let remaining = size - entry.compressed
            guard remaining > 0 else {
                try endBody()
                return nil
            }
            let length = Int(min(remaining, UInt64(min(queue.count, zlibPassSize))))
            guard length > 0 else { return nil }
            return try emit(queue.peek(length), consuming: length)
        }
    }

    private func inflateBody(_ entry: Current) throws -> Found? {
        guard let engine else { throw ZIPError.malformedHeader }
        var range = queue.range
        if let declared = entry.header.compressedSize {
            let remaining = declared - entry.compressed
            range = range.lowerBound..<range.lowerBound + Int(min(remaining, UInt64(range.count)))
        }
        guard !range.isEmpty else {
            // Every declared byte has been used and the stream has not ended.
            if let declared = entry.header.compressedSize, entry.compressed == declared {
                throw ZIPError.malformedHeader
            }
            return nil
        }
        let limit = min(limits.maxEntryUncompressedSize,
                        limits.maxTotalUncompressedSize - (produced - entry.uncompressed))
        let pass = try engine.step(queue.storage, range: range,
                                   room: roomForPass(produced: entry.uncompressed, limit: limit))
        current?.compressed += UInt64(pass.consumed)
        let data = pass.output
        queue.consume(pass.consumed)
        let found = data.isEmpty ? nil : try emit(data, consuming: 0)
        if pass.ended { try endBody() }
        return found
    }

    /// Passes on a piece of the current entry. `consuming` is its length in the archive,
    /// zero when the caller has already accounted for that.
    private func emit(_ bytes: ArraySlice<UInt8>, consuming: Int) throws -> Found {
        guard var entry = current else { throw ZIPError.malformedHeader }
        let size = entry.uncompressed + UInt64(bytes.count)
        try checkSize(size)
        let data = Data(bytes)
        entry.crc.update(bytes)
        entry.uncompressed = size
        entry.compressed += UInt64(consuming)
        produced += UInt64(bytes.count)
        current = entry
        queue.consume(consuming)
        return .data(data)
    }

    /// The end of a stored entry with a descriptor is declared nowhere, so it is found: a
    /// signature followed by the CRC and sizes of exactly the bytes read so far. The last
    /// bytes are held back until it is known they are not the descriptor.
    private func scanStored(_ entry: Current) throws -> Found? {
        let width = entry.zip64 ? 8 : 4
        let need = 8 + 2 * width
        var crc = entry.crc
        var checked = 0
        var at = 0
        while at + need <= queue.count, at < zlibPassSize {
            if queue[at] == 0x50, queue.uint32(at) == ZIPFormat.descriptor {
                crc.update(queue.peek(at).dropFirst(checked))
                checked = at
                let size = entry.compressed + UInt64(at)
                let declared = width == 8 ? queue.uint64(at + 8) : UInt64(queue.uint32(at + 8))
                if queue.uint32(at + 4) == crc.value, declared == size {
                    if at > 0 { return try emit(queue.peek(at), consuming: at) }
                    try endBody()
                    return nil
                }
            }
            at += 1
        }
        guard at > 0 else { return nil }
        return try emit(queue.peek(at), consuming: at)
    }

    /// Moves on from an entry's contents.
    private func endBody() throws {
        guard let entry = current else { throw ZIPError.malformedHeader }
        state = .descriptor
        guard !entry.descriptor else { return }
        guard entry.compressed == entry.header.compressedSize,
              entry.uncompressed == entry.header.uncompressedSize else {
            throw ZIPError.malformedHeader
        }
    }

    /// Reads the data descriptor, if the entry has one, and checks the entry.
    private func readDescriptor() throws -> Found? {
        guard let entry = current else { throw ZIPError.malformedHeader }
        var expected = entry.header.crc32 ?? 0
        if entry.descriptor {
            let width = entry.zip64 ? 8 : 4
            guard queue.count >= 4 else { return nil }
            // The signature is optional.
            let start = queue.uint32(0) == ZIPFormat.descriptor ? 4 : 0
            guard queue.count >= start + 4 + 2 * width else { return nil }
            expected = queue.uint32(start)
            let compressed = width == 8 ? queue.uint64(start + 4) : UInt64(queue.uint32(start + 4))
            let uncompressed = width == 8
                ? queue.uint64(start + 12) : UInt64(queue.uint32(start + 8))
            guard compressed == entry.compressed, uncompressed == entry.uncompressed else {
                throw ZIPError.malformedHeader
            }
            queue.consume(start + 4 + 2 * width)
        }
        guard expected == entry.crc.value else {
            throw ZIPError.checksumMismatch(path: entry.header.path, expected: expected,
                                            actual: entry.crc.value)
        }
        let trailer = ZIPEntryTrailer(
            path: entry.header.path, crc32: expected,
            compressedSize: entry.compressed, uncompressedSize: entry.uncompressed)
        unmatched[entry.offset] = trailer
        methods[entry.offset] = entry.header.method
        completed += 1
        current = nil
        state = .header
        return .end(trailer)
    }

    // MARK: - Central directory

    private func readCentral() throws -> Bool {
        guard queue.count >= 4 else { return false }
        let signature = queue.uint32(0)
        if signature == ZIPFormat.zip64End {
            state = .zip64End
            return true
        }
        if signature == ZIPFormat.end {
            state = .endRecord
            return true
        }
        guard signature == ZIPFormat.centralHeader else { throw ZIPError.invalidSignature }
        guard let record = try ZIPCentralRecord.take(from: &queue) else { return false }
        let header = record.header
        // More records than entries would grow without bound.
        guard directory.count < completed else {
            throw ZIPStreamError.directoryMismatch(path: header.path)
        }
        let entry = unmatched.removeValue(forKey: header.localHeaderOffset)
        if verify {
            guard let entry, entry.path == header.path, entry.crc32 == header.crc32,
                  entry.compressedSize == header.compressedSize,
                  entry.uncompressedSize == header.uncompressedSize,
                  methods[header.localHeaderOffset] == header.method else {
                throw ZIPStreamError.directoryMismatch(path: header.path)
            }
        }
        directory.append(header)
        return true
    }

    private func skipZip64End() throws -> Bool {
        guard queue.count >= ZIPFormat.zip64EndSize else { return false }
        let (size, overflow) = queue.uint64(4).addingReportingOverflow(12)
        // This package and every common writer emit no extensible data.
        guard !overflow, size == UInt64(ZIPFormat.zip64EndSize) else { throw ZIPError.malformedHeader }
        try checkDirectory(count: queue.uint64(32), offset: queue.uint64(48))
        queue.consume(ZIPFormat.zip64EndSize)
        state = .locator
        return true
    }

    private func readEndRecord() throws -> Bool {
        guard queue.count >= ZIPFormat.endSize else { return false }
        guard queue.uint32(0) == ZIPFormat.end else { throw ZIPError.invalidSignature }
        let total = ZIPFormat.endSize + Int(queue.uint16(20))
        guard queue.count >= total else { return false }
        let count = queue.uint16(10)
        let offset = queue.uint32(16)
        try checkDirectory(count: count == 0xFFFF ? nil : UInt64(count),
                           offset: offset == ZIPFormat.overflow ? nil : UInt64(offset))
        queue.consume(total)
        state = .done
        return true
    }

    /// The end records must describe the directory that was actually read.
    private func checkDirectory(count: UInt64?, offset: UInt64?) throws {
        guard verify else { return }
        if let missing = unmatched.min(by: { $0.key < $1.key }) {
            throw ZIPStreamError.directoryMismatch(path: missing.value.path)
        }
        guard count.map({ $0 == UInt64(directory.count) }) ?? true,
              offset.map({ $0 == directoryStart }) ?? true else {
            throw ZIPStreamError.directoryMismatch(path: "")
        }
    }
}

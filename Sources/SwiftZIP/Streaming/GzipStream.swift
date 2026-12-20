import Foundation

/// Gzip for data that arrives, or must leave, in pieces.
///
/// Both functions work on any `AsyncSequence` of `Data` and hold no more than one chunk plus
/// one pass of output in memory.
public enum GzipStream: Sendable {

    /// Decompresses a gzip stream of one or more members as its chunks arrive.
    ///
    /// Each member's CRC-32 and size are checked **at its end**, after its contents have been
    /// delivered. Treat the output as unverified until the sequence finishes without
    /// throwing.
    ///
    /// - Parameters:
    ///   - source: The compressed bytes, in any chunking.
    ///   - limit: The largest total output accepted.
    /// - Returns: The contents, in pieces.
    public static func decompress<Source: AsyncSequence & Sendable>(
        _ source: Source, limit: UInt64 = ZIPLimits.defaultMaxEntryUncompressedSize
    ) -> Decompressed<Source> where Source.Element == Data {
        Decompressed(source: source, limit: limit)
    }

    /// Compresses chunks into one gzip member. The bytes are those
    /// ``GzipMember/compress(_:level:)`` gives for the joined input.
    ///
    /// - Parameters:
    ///   - source: The bytes to compress, in any chunking.
    ///   - level: The compression level.
    /// - Returns: The member, in pieces.
    public static func compress<Source: AsyncSequence & Sendable>(
        _ source: Source, level: CompressionLevel = .normal
    ) -> Compressed<Source> where Source.Element == Data {
        Compressed(source: source, level: level)
    }

    /// The output of ``decompress(_:limit:)``.
    public struct Decompressed<Source: AsyncSequence & Sendable>: AsyncSequence, Sendable
    where Source.Element == Data {
        /// Pieces of `Data`.
        public typealias Element = Data
        let source: Source
        let limit: UInt64

        /// Starts reading the source.
        public func makeAsyncIterator() -> Iterator {
            Iterator(source: source.makeAsyncIterator(), limit: limit)
        }

        /// Pulls compressed chunks only as output is asked for.
        public struct Iterator: AsyncIteratorProtocol {
            var source: Source.AsyncIterator
            private let reader: GzipMemberParser

            init(source: Source.AsyncIterator, limit: UInt64) {
                self.source = source
                reader = GzipMemberParser(limit: limit)
            }

            /// The next piece of output, or `nil` at the end.
            public mutating func next() async throws -> Data? {
                // Before any output: buffered input can give piece after piece without
                // the source being asked again.
                try Task.checkCancellation()
                var output = try reader.step()
                while output == nil, !reader.isFinished {
                    try Task.checkCancellation()
                    if let chunk = try await source.next() {
                        reader.queue.append(chunk)
                        output = try reader.step()
                    } else {
                        try reader.finish()
                    }
                }
                return output
            }
        }
    }

    /// The output of ``compress(_:level:)``.
    public struct Compressed<Source: AsyncSequence & Sendable>: AsyncSequence, Sendable
    where Source.Element == Data {
        /// Pieces of `Data`.
        public typealias Element = Data
        let source: Source
        let level: CompressionLevel

        /// Starts reading the source.
        public func makeAsyncIterator() -> Iterator {
            Iterator(source: source.makeAsyncIterator(), level: level)
        }

        /// Pulls input only as output is asked for.
        public struct Iterator: AsyncIteratorProtocol {
            var source: Source.AsyncIterator
            let level: CompressionLevel
            private var engine: DeflateEngine?
            private var crc = RunningCRC()
            private var size: UInt64 = 0
            private var finished = false

            init(source: Source.AsyncIterator, level: CompressionLevel) {
                self.source = source
                self.level = level
            }

            /// The next piece of output, or `nil` at the end.
            public mutating func next() async throws -> Data? {
                guard !finished else { return nil }
                var output = Data()
                if engine == nil {
                    engine = try DeflateEngine(level: level)
                    output.append(contentsOf: [0x1F, 0x8B, 0x08, 0, 0, 0, 0, 0,
                                               GzipMember.extraFlags(for: level), 0xFF])
                }
                guard let engine else { return nil }
                while output.isEmpty || output.count == 10 {
                    try Task.checkCancellation()
                    guard let chunk = try await source.next() else {
                        output.append(try engine.compress([], finish: true))
                        output.appendUInt32(crc.value)
                        output.appendUInt32(GzipMember.isizeField(forByteCount: size))
                        finished = true
                        return output
                    }
                    let bytes = [UInt8](chunk)
                    crc.update(bytes[...])
                    size &+= UInt64(bytes.count)
                    output.append(try engine.compress(bytes, finish: false))
                }
                return output
            }
        }
    }
}

/// The member-by-member state of a streaming gzip read.
///
/// Not `Sendable`: each belongs to one iterator.
final class GzipMemberParser {
    /// The longest member header accepted: FNAME and FCOMMENT have no length field.
    private static let maxHeader = 128 * 1024

    private enum State { case header, extraLength, extra, name, comment, headerCRC, body, trailer }

    var queue = ByteQueue()
    private let limit: UInt64
    private var state = State.header
    private var engine: InflateEngine?
    private var crc = RunningCRC()
    private var memberSize: UInt64 = 0
    private var total: UInt64 = 0
    private var members = 0
    private var flags: UInt8 = 0
    private var headerLength = 0
    private var extraRemaining = 0
    /// Whether the input has ended cleanly.
    private(set) var isFinished = false

    /// What one move of the parser came to.
    private enum Move {
        case output(Data)
        case again
        case needInput
    }

    init(limit: UInt64) {
        self.limit = limit
    }

    /// The next piece of output, or `nil` when more input is needed.
    func step() throws -> Data? {
        var move = try advance()
        while case .again = move { move = try advance() }
        guard case .output(let data) = move else { return nil }
        return data
    }

    private func advance() throws -> Move {
        switch state {
        case .header, .extraLength, .extra, .name, .comment, .headerCRC:
            return try parseHeader() ? .again : .needInput
        case .body:
            return try inflateBody()
        case .trailer:
            guard queue.count >= 8 else { return .needInput }
            let expected = queue.uint32(0)
            guard expected == crc.value else {
                throw ZIPError.checksumMismatch(path: nil, expected: expected, actual: crc.value)
            }
            guard queue.uint32(4) == UInt32(truncatingIfNeeded: memberSize) else {
                throw ZIPError.malformedHeader
            }
            queue.consume(8)
            members += 1
            state = .header
            return .again
        }
    }

    private func inflateBody() throws -> Move {
        guard let engine, !queue.isEmpty else { return .needInput }
        let pass = try engine.step(queue.storage, range: queue.range,
                                   room: roomForPass(produced: total, limit: limit))
        queue.consume(pass.consumed)
        total += UInt64(pass.output.count)
        guard total <= limit else {
            throw ZIPError.limitExceeded(.entryUncompressedSize, value: total, maximum: limit)
        }
        memberSize += UInt64(pass.output.count)
        crc.update(pass.output)
        if pass.ended { state = .trailer }
        if !pass.output.isEmpty { return .output(Data(pass.output)) }
        return pass.ended || pass.consumed > 0 ? .again : .needInput
    }

    /// Checks that the input ended between members.
    func finish() throws {
        guard state == .header, queue.isEmpty, members > 0 else { throw ZIPError.truncated }
        isFinished = true
    }

    /// Consumes as much of one header field as has arrived, so no byte is looked at twice
    /// however the input is chunked. Returns `false` when more input is needed.
    private func parseHeader() throws -> Bool {
        switch state {
        case .header:
            guard !queue.isEmpty else { return false }
            guard queue[0] == 0x1F else { throw ZIPError.invalidSignature }
            guard queue.count >= 2 else { return false }
            guard queue[1] == 0x8B else { throw ZIPError.invalidSignature }
            guard queue.count >= 10 else { return false }
            guard queue[2] == 8 else {
                throw ZIPError.unsupportedCompressionMethod(UInt16(queue[2]))
            }
            flags = queue[3]
            headerLength = 0
            try take(10)
            state = .extraLength
        case .extraLength:
            guard flags & 0x04 != 0 else {
                state = .name
                return true
            }
            guard queue.count >= 2 else { return false }
            extraRemaining = Int(queue.uint16(0))
            try take(2)
            state = .extra
        case .extra:
            let length = min(extraRemaining, queue.count)
            try take(length)
            extraRemaining -= length
            guard extraRemaining == 0 else { return false }
            state = .name
        case .name:
            guard try flags & 0x08 == 0 || skipString() else { return false }
            state = .comment
        case .comment:
            guard try flags & 0x10 == 0 || skipString() else { return false }
            state = .headerCRC
        case .headerCRC:
            if flags & 0x02 != 0 {
                guard queue.count >= 2 else { return false }
                try take(2)
            }
            try startBody()
        case .body, .trailer:
            break
        }
        return true
    }

    /// Consumes up to and including a NUL; `false` when it has not arrived yet.
    private func skipString() throws -> Bool {
        if let end = queue.peek(queue.count).firstIndex(of: 0) {
            try take(end - queue.head + 1)
            return true
        }
        try take(queue.count)
        return false
    }

    private func take(_ length: Int) throws {
        headerLength += length
        guard headerLength <= Self.maxHeader else { throw ZIPError.malformedHeader }
        queue.consume(length)
    }

    private func startBody() throws {
        if let engine {
            try engine.reset()
        } else {
            engine = try InflateEngine()
        }
        crc = RunningCRC()
        memberSize = 0
        state = .body
    }
}

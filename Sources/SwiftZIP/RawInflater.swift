import Foundation

/// Inflates raw DEFLATE streams that sit inside a larger buffer, and reports how much of the
/// buffer each one used.
///
/// A gzip member's trailer follows its DEFLATE stream, which does not declare its own length,
/// so the decoder has to say where it stopped. One instance serves every member of a file, so
/// a file of many tiny members costs time in proportion to its size.
///
/// Not `Sendable`: it is created and used inside one call.
final class RawInflater {
    private let engine: InflateEngine

    init() throws {
        engine = try InflateEngine()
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
        try engine.reset()
        var offset = start
        var ended = false
        while !ended {
            let pass = try engine.step(
                input, range: offset..<input.count,
                room: roomForPass(produced: UInt64(output.count), limit: limit))
            offset += pass.consumed
            output.append(contentsOf: pass.output)
            guard UInt64(output.count) <= limit else {
                throw ZIPError.limitExceeded(.entryUncompressedSize,
                                             value: UInt64(output.count), maximum: limit)
            }
            ended = pass.ended
            // No progress and no more input to offer: the stream never finishes.
            guard ended || pass.consumed > 0 || !pass.output.isEmpty else { throw ZIPError.truncated }
        }
        return offset - start
    }
}

/// The most one pass may produce: a full pass while the limit is far off; near it, one byte
/// more than the limit allows, so crossing it is detected without inflating further.
func roomForPass(produced: UInt64, limit: UInt64) -> Int {
    let room = limit > produced ? limit - produced : 0
    return room < UInt64(zlibPassSize) ? Int(room) + 1 : zlibPassSize
}

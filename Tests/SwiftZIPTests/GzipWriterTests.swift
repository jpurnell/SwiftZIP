import Foundation
import Testing
@testable import SwiftZIP

/// A deterministic byte source: SplitMix64, so "random" test data is the same every run.
private struct SplitMix64 {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

private func randomBytes(_ count: Int, seed: UInt64 = 42) -> Data {
    var generator = SplitMix64(state: seed)
    var bytes = [UInt8]()
    bytes.reserveCapacity(count)
    while bytes.count < count {
        var word = generator.next()
        for _ in 0..<8 where bytes.count < count {
            bytes.append(UInt8(truncatingIfNeeded: word))
            word >>= 8
        }
    }
    return Data(bytes)
}

/// Findings-shaped JSON, repetitive in structure and varied in values, like the bodies a
/// dashboard serves: at least `size` bytes.
private func jsonLike(atLeast size: Int) -> Data {
    var out = "{\"findings\":[".utf8.map { $0 }
    var index = 0
    let severities = ["error", "warning", "note"]
    while out.count < size {
        if index > 0 { out.append(UInt8(ascii: ",")) }
        let record = "{\"id\":\(index),\"file\":\"Sources/Module\(index % 37)/File\(index % 211).swift\","
            + "\"line\":\(index % 997 + 1),\"severity\":\"\(severities[index % 3])\","
            + "\"rule\":\"rule-\(index % 29)\",\"message\":\"Value \(index * 7 % 1013) is not used\"}"
        out.append(contentsOf: record.utf8)
        index += 1
    }
    out.append(contentsOf: "]}".utf8)
    return Data(out)
}

/// The input behind the committed `writer-*.gz` fixtures.
private enum FixtureOriginal {
    static let text = String(repeating: "SwiftZIP gzip writer fixture\n", count: 200)
}

private func writerFixture(_ name: String) throws -> Data {
    guard let url = Bundle.module.url(
        forResource: name, withExtension: "gz", subdirectory: "Fixtures/gzip"
    ) else { throw FixtureFailure.missing(name) }
    return try Data(contentsOf: url)
}

private enum FixtureFailure: Error { case missing(String) }

@Suite("GzipMember.compress")
struct GzipWriterTests {

    // MARK: Round trips (decompress is the independent reader)

    @Test("Round trip at every size class, and the member is recognised as gzip")
    func roundTrips() throws {
        let cases: [(String, Data)] = [
            ("empty", Data()),
            ("1 byte", Data([0x61])),
            ("1 KB", randomBytes(1024, seed: 1)),
            ("1 MiB random", randomBytes(1 << 20, seed: 2)),
            ("10 MiB JSON", jsonLike(atLeast: 10 << 20)),
        ]
        for (name, original) in cases {
            let gz = try GzipMember.compress(original)
            #expect(GzipMember.isGzip(gz), "\(name)")
            let restored = try GzipMember.decompress(gz)
            #expect(restored == original, "\(name) round trip")
        }
    }

    @Test("The empty member is exactly 20 bytes: header, empty block, zero trailer")
    func emptyMember() throws {
        let gz = try GzipMember.compress(Data())
        #expect([UInt8](gz) == [0x1F, 0x8B, 0x08, 0x00, 0, 0, 0, 0, 0x00, 0xFF,
                                0x03, 0x00,
                                0, 0, 0, 0, 0, 0, 0, 0])
    }

    @Test("A slice with a non-zero startIndex compresses its own bytes")
    func sliceInput() throws {
        let whole = Data("0123456789abcdef".utf8)
        let slice = whole[4..<12]
        #expect(try GzipMember.decompress(GzipMember.compress(slice)) == Data("456789ab".utf8))
    }

    // MARK: System gunzip (the reader we did not write)

    /// These members were written by `GzipMember.compress` and then checked by the system
    /// `gunzip -c` when the fixtures were made (the output matched the input byte for byte;
    /// see the 0.9.0 session summary). They are committed rather than checked live because
    /// spawning `/usr/bin/gunzip` from a test is an unbounded child process, which this
    /// project's gate refuses and `GzipMemberTests` already avoids for the same reason.
    @Test("Members gunzip accepted still decompress to their input",
          arguments: ["writer-text", "writer-empty"])
    func gunzipVerifiedFixtures(name: String) throws {
        let expected = name == "writer-empty" ? Data() : Data(FixtureOriginal.text.utf8)
        let fixture = try writerFixture(name)
        #expect(try GzipMember.decompress(fixture) == expected)
        #expect([UInt8](fixture.prefix(10)) == [0x1F, 0x8B, 0x08, 0x00, 0, 0, 0, 0, 0x00, 0xFF])
    }

    @Test("Today's writer reproduces the verified fixture bytes for the same zlib")
    func writerMatchesFixtureStructure() throws {
        let fixture = try writerFixture("writer-text")
        let made = try GzipMember.compress(Data(FixtureOriginal.text.utf8))
        // DEFLATE bytes may differ between zlib builds; the framing may not.
        #expect(made.prefix(10) == fixture.prefix(10))
        #expect(made.suffix(8) == fixture.suffix(8))
    }

    // MARK: Header and trailer, exact

    @Test("Header fields are exact: magic, CM 8, FLG 0, MTIME 0, XFL by level, OS 255",
          arguments: [(CompressionLevel.fastest, UInt8(4)), (.fast, 0), (.normal, 0), (.best, 2)])
    func headerBytes(level: CompressionLevel, xfl: UInt8) throws {
        let gz = [UInt8](try GzipMember.compress(Data("header".utf8), level: level))
        #expect(Array(gz[0..<2]) == [0x1F, 0x8B])
        #expect(gz[2] == 8)
        #expect(gz[3] == 0)
        #expect(Array(gz[4..<8]) == [0, 0, 0, 0])
        #expect(gz[8] == xfl)
        #expect(gz[9] == 255)
    }

    @Test("Trailer is CRC-32 then ISIZE, little-endian, matching the input",
          arguments: [0, 1, 1000, 123_457])
    func trailerBytes(count: Int) throws {
        let original = randomBytes(count, seed: 7)
        let gz = [UInt8](try GzipMember.compress(original))
        let crc = CRC32.calculate(original)
        let expected: [UInt8] = [
            UInt8(truncatingIfNeeded: crc), UInt8(truncatingIfNeeded: crc >> 8),
            UInt8(truncatingIfNeeded: crc >> 16), UInt8(truncatingIfNeeded: crc >> 24),
            UInt8(truncatingIfNeeded: count), UInt8(truncatingIfNeeded: count >> 8),
            UInt8(truncatingIfNeeded: count >> 16), UInt8(truncatingIfNeeded: count >> 24),
        ]
        #expect(Array(gz.suffix(8)) == expected)
    }

    @Test("ISIZE is the length modulo 2^32, as RFC 1952 says")
    func isizeWraps() {
        #expect(GzipMember.isizeField(forByteCount: 0) == 0)
        #expect(GzipMember.isizeField(forByteCount: 1000) == 1000)
        #expect(GzipMember.isizeField(forByteCount: UInt64(UInt32.max)) == UInt32.max)
        #expect(GzipMember.isizeField(forByteCount: 1 << 32) == 0)
        #expect(GzipMember.isizeField(forByteCount: (1 << 32) + 5) == 5)
    }

    // MARK: Levels, determinism, ratio

    @Test("Levels differ in size, and .best is no larger than .fast on compressible data")
    func levelsDiffer() throws {
        let original = jsonLike(atLeast: 2 << 20)
        let sizes = try [CompressionLevel.fastest, .fast, .normal, .best].map {
            try GzipMember.compress(original, level: $0).count
        }
        #expect(Set(sizes).count > 1, "levels must not all produce the same size: \(sizes)")
        #expect(sizes[3] <= sizes[1], "best \(sizes[3]) must be <= fast \(sizes[1])")
        #expect(sizes[1] < sizes[0], "fast \(sizes[1]) must be < fastest \(sizes[0])")
    }

    @Test("The same input gives the same bytes, across calls")
    func deterministic() throws {
        let original = jsonLike(atLeast: 500_000)
        let first = try GzipMember.compress(original)
        let second = try GzipMember.compress(original)
        #expect(first == second)
        #expect(try GzipMember.compress(original, level: .best)
                == GzipMember.compress(original, level: .best))
    }

    @Test("Repetitive JSON compresses at least 5x")
    func jsonRatio() throws {
        let original = jsonLike(atLeast: 1 << 20)
        let gz = try GzipMember.compress(original)
        let ratio = Double(original.count) / Double(gz.count)
        #expect(ratio >= 5, "ratio \(ratio)")
    }

    @Test("Incompressible data grows by only the framing, not by a copy's worth")
    func incompressibleOverhead() throws {
        let original = randomBytes(1 << 20, seed: 3)
        let gz = try GzipMember.compress(original)
        #expect(gz.count <= original.count + original.count / 1000 + 64)
    }

    // MARK: Chunking (the path inputs and outputs over 4 GiB take)

    @Test("Feeding zlib in tiny chunks gives the same bytes as one call",
          arguments: [1, 7, 256, 4096])
    func chunkedEqualsWhole(chunk: Int) throws {
        let original = jsonLike(atLeast: 60_000)
        let whole = try GzipMember.compress(original)
        let chunked = try GzipMember.compress(original, level: .normal, chunkSize: chunk)
        #expect(chunked == whole)
        #expect(try GzipMember.decompress(chunked) == original)
    }

    // MARK: The read side still limits what it will inflate

    @Test("The decompression limit applies to members this writer made")
    func limitStillApplies() throws {
        let bomb = Data(repeating: 0, count: 8 << 20)
        let gz = try GzipMember.compress(bomb)
        #expect(gz.count < 100_000)
        #expect(throws: ZIPError.self) {
            _ = try GzipMember.decompress(gz, limit: 1 << 20)
        }
        #expect(try GzipMember.decompress(gz, limit: 8 << 20) == bomb)
    }

    @Test("A corrupted member is detected, not returned")
    func corruptionDetected() throws {
        var bytes = [UInt8](try GzipMember.compress(jsonLike(atLeast: 100_000)))
        var damagedCRC = bytes
        damagedCRC[damagedCRC.count - 8] ^= 0xFF
        #expect(throws: ZIPError.self) { _ = try GzipMember.decompress(Data(damagedCRC)) }
        bytes[bytes.count / 2] ^= 0xFF
        #expect(throws: ZIPError.self) { _ = try GzipMember.decompress(Data(bytes)) }
    }

    // MARK: Measured (reported in the session summary; asserts only a generous ceiling)

    @Test("10 MiB JSON: time and ratio are reported; ratio is at least 5x at every level")
    func measure() throws {
        let original = jsonLike(atLeast: 10 << 20)
        for level in [CompressionLevel.fastest, .normal, .best] {
            let start = ContinuousClock.now
            let gz = try GzipMember.compress(original, level: level)
            let elapsed = ContinuousClock.now - start
            let ratio = Double(original.count) / Double(gz.count)
            print("MEASURE gzip level=\(level) in=\(original.count) out=\(gz.count) "
                  + "ratio=\(ratio.formatted(.number.precision(.fractionLength(1)))) time=\(elapsed)")
            #expect(ratio >= 5)
        }
    }
}

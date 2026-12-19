import Foundation
import Testing
@testable import SwiftZIP

/// Multi-member gzip (RFC 1952 section 2.2): members follow one another with nothing between.
/// The concatenated fixtures are `cat` of system-`gzip` members, and `gzip -dc` produces the
/// expected text for each.
private enum Text {
    static let plain = "hello, concordance\nsecond line\n"
    static let unicode = "café — naïve — 🎵\n"
}

private struct FixtureMissing: Error {}

private func fixture(_ name: String) throws -> Data {
    guard let url = Bundle.module.url(
        forResource: name, withExtension: "gz", subdirectory: "Fixtures/gzip"
    ) else { throw FixtureMissing() }
    return try Data(contentsOf: url)
}

private func text(_ data: Data) -> String {
    String(decoding: data, as: UTF8.self)
}

@Suite("Multi-member gzip")
struct GzipMultiMemberTests {
    @Test("Two members, with different header variants, are joined")
    func twoMembers() throws {
        let out = try GzipMember.decompress(try fixture("two-members"))
        #expect(text(out) == Text.plain + Text.plain)
    }

    @Test("An empty member in the middle contributes nothing")
    func emptyMiddleMember() throws {
        let out = try GzipMember.decompress(try fixture("three-members-empty-middle"))
        #expect(text(out) == Text.plain + Text.unicode)
    }

    @Test("A lone empty member from system gzip reads as empty")
    func loneEmptyMember() throws {
        #expect(try GzipMember.decompress(try fixture("empty")).isEmpty)
    }

    @Test("Members from this package's writer concatenate")
    func writerMembers() throws {
        var joined = try GzipMember.compress(Data("first ".utf8))
        joined.append(try GzipMember.compress(Data()))
        joined.append(try GzipMember.compress(Data("second".utf8), level: .best))
        #expect(text(try GzipMember.decompress(joined)) == "first second")
    }

    @Test("Bytes after the last member that are not a member are an error", arguments: [
        Data("garbage!!".utf8), Data(count: 16), Data([0x00]), Data([0x1F]),
    ])
    func trailingBytes(tail: Data) throws {
        let input = try fixture("no-name") + tail
        #expect(throws: ZIPError.invalidSignature) {
            _ = try GzipMember.decompress(input)
        }
    }

    @Test("A trailing bare magic number is a truncated member")
    func trailingMagic() throws {
        let input = try fixture("no-name") + Data([0x1F, 0x8B])
        #expect(throws: ZIPError.truncated) { _ = try GzipMember.decompress(input) }
    }

    @Test("A wrong CRC in the second member fails the whole call")
    func secondMemberCRC() throws {
        var bytes = [UInt8](try fixture("two-members"))
        bytes[bytes.count - 8] ^= 0xFF
        let expected = CRC32.calculate(Data(Text.plain.utf8))
        #expect(throws: ZIPError.checksumMismatch(
            path: nil, expected: expected ^ 0xFF, actual: expected)) {
            _ = try GzipMember.decompress(Data(bytes))
        }
    }

    @Test("A damaged DEFLATE stream in the second member fails the whole call")
    func secondMemberPayload() throws {
        let first = try fixture("no-name")
        var second = [UInt8](try fixture("large"))
        for index in 14..<40 { second[index] ^= 0xFF }
        #expect(throws: ZIPError.self) {
            _ = try GzipMember.decompress(first + Data(second))
        }
    }

    @Test("A wrong ISIZE in the first member is reported, CRC intact")
    func firstMemberSize() throws {
        var bytes = [UInt8](try fixture("two-members"))
        let firstLength = try fixture("no-name").count
        bytes[firstLength - 4] &+= 1
        #expect(throws: ZIPError.malformedHeader) {
            _ = try GzipMember.decompress(Data(bytes))
        }
    }

    @Test("A file cut off inside the second member is truncated")
    func truncatedSecondMember() throws {
        let input = try fixture("two-members").dropLast(10)
        #expect(throws: ZIPError.truncated) { _ = try GzipMember.decompress(input) }
    }

    @Test("A second member cut off before its trailer ends is truncated")
    func truncatedTrailer() throws {
        let input = try fixture("two-members").dropLast(3)
        #expect(throws: ZIPError.truncated) { _ = try GzipMember.decompress(input) }
    }

    @Test("The limit covers all members together")
    func cumulativeLimit() throws {
        let input = try fixture("two-members")
        let total = UInt64(2 * Text.plain.utf8.count)
        #expect(throws: ZIPError.limitExceeded(
            .entryUncompressedSize, value: total, maximum: total - 1)) {
            _ = try GzipMember.decompress(input, limit: total - 1)
        }
        #expect(try GzipMember.decompress(input, limit: total).count == Int(total))
    }

    @Test("Many small members cannot multiply the limit")
    func manyMembers() throws {
        let member = try GzipMember.compress(Data(repeating: 0x41, count: 1024))
        let input = (0..<1000).reduce(into: Data()) { joined, _ in joined.append(member) }
        #expect(throws: ZIPError.limitExceeded(
            .entryUncompressedSize, value: 102_401, maximum: 102_400)) {
            _ = try GzipMember.decompress(input, limit: 102_400)
        }
        #expect(try GzipMember.decompress(input).count == 1_024_000)
    }

    @Test("Members larger than one output chunk decode and join")
    func largeMembers() throws {
        let original = Data((0..<700_000).map { UInt8(truncatingIfNeeded: $0 / 7) })
        let member = try GzipMember.compress(original)
        #expect(try GzipMember.decompress(member + member) == original + original)
    }

    @Test("A slice of a larger buffer reads every member")
    func slice() throws {
        let padded = Data([0xAA, 0xBB, 0xCC]) + (try fixture("two-members"))
        let out = try GzipMember.decompress(padded[3...])
        #expect(text(out) == Text.plain + Text.plain)
    }

    @Test("read(contentsOf:) reads every member")
    func readFile() throws {
        guard let url = Bundle.module.url(
            forResource: "two-members", withExtension: "gz", subdirectory: "Fixtures/gzip"
        ) else { throw FixtureMissing() }
        #expect(text(try GzipMember.read(contentsOf: url)) == Text.plain + Text.plain)
    }
}

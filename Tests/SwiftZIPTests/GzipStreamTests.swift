import Foundation
import Testing
@testable import SwiftZIP

@Suite("Streaming gzip")
struct GzipStreamTests {
    static let text = "hello, concordance\nsecond line\n"

    @Test("Every chunk size reads a multi-member file", arguments: [1, 2, 3, 7, 10, 17, 4096])
    func chunkSizes(size: Int) async throws {
        let input = try fixtureData("two-members.gz", in: "gzip")
        let out = try await collect(GzipStream.decompress(Chunked(input, size)))
        #expect(String(decoding: out, as: UTF8.self) == Self.text + Self.text)
    }

    @Test("Header variants and empty members", arguments: [
        "no-name.gz", "with-name.gz", "empty.gz", "three-members-empty-middle.gz", "large.gz",
    ])
    func matchesEager(name: String) async throws {
        let input = try fixtureData(name, in: "gzip")
        let out = try await collect(GzipStream.decompress(Chunked(input, 5)))
        #expect(try out == GzipMember.decompress(input))
    }

    @Test("Every truncation is reported", arguments: ["two-members.gz", "writer-empty.gz"])
    func truncation(name: String) async throws {
        let input = try fixtureData(name, in: "gzip")
        let firstMember = try fixtureData("no-name.gz", in: "gzip").count
        for length in 0..<input.count where !(name == "two-members.gz" && length == firstMember) {
            await #expect(throws: ZIPError.self, "length \(length)") {
                _ = try await collect(GzipStream.decompress(Chunked(input.prefix(length), 3)))
            }
        }
    }

    @Test("Trailing bytes, a bad CRC and a bad size are errors")
    func damaged() async throws {
        let good = try fixtureData("no-name.gz", in: "gzip")
        await #expect(throws: ZIPError.invalidSignature) {
            _ = try await collect(GzipStream.decompress(Chunked(good + Data("junk".utf8), 4)))
        }
        var badSize = [UInt8](good)
        badSize[badSize.count - 4] &+= 1
        await #expect(throws: ZIPError.malformedHeader) {
            _ = try await collect(GzipStream.decompress(Chunked(Data(badSize), 4)))
        }
        var badCRC = [UInt8](good)
        badCRC[badCRC.count - 8] ^= 1
        await #expect(throws: ZIPError.self) {
            _ = try await collect(GzipStream.decompress(Chunked(Data(badCRC), 4)))
        }
    }

    @Test("A header that never ends is refused")
    func endlessName() async throws {
        let input = Data([0x1F, 0x8B, 8, 8, 0, 0, 0, 0, 0, 3]) + Data(repeating: 0x41, count: 200_000)
        await #expect(throws: ZIPError.malformedHeader) {
            _ = try await collect(GzipStream.decompress(Chunked(input, 1000)))
        }
    }

    @Test("The limit stops a bomb, across members")
    func limit() async throws {
        let member = try GzipMember.compress(Data(count: 1_000_000))
        await #expect(throws: ZIPError.limitExceeded(
            .entryUncompressedSize, value: 1_500_001, maximum: 1_500_000)) {
            _ = try await collect(GzipStream.decompress(
                Chunked(member + member, 100), limit: 1_500_000))
        }
    }

    @Test("Compressing in chunks gives the same bytes as compressing at once",
          arguments: [1, 1000, 100_000])
    func compress(size: Int) async throws {
        let original = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 / 3) })
        let input = size == 1 ? original.prefix(500) : original
        let out = try await collect(GzipStream.compress(Chunked(input, size)))
        #expect(try out == GzipMember.compress(input))
    }

    @Test("An empty stream compresses to an empty member")
    func compressNothing() async throws {
        let out = try await collect(GzipStream.compress(Chunked(Data(), 10), level: .best))
        #expect(try out == GzipMember.compress(Data(), level: .best))
    }
}

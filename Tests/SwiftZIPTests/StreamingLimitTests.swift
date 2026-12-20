import Foundation
import Testing
@testable import SwiftZIP

/// An archive of one entry with a data descriptor, built by hand so any field can be wrong.
private func descriptorArchive(name: Data, extra: Data, contents: Data) -> Data {
    let crc = CRC32.calculate(contents)
    let size = UInt32(contents.count)
    var archive = Data()
    archive.appendUInt32(0x04034B50)
    for field: UInt16 in [20, 8, 0, 0, 0] { archive.appendUInt16(field) }
    for field: UInt32 in [0, 0, 0] { archive.appendUInt32(field) }
    archive.appendUInt16(UInt16(name.count))
    archive.appendUInt16(UInt16(extra.count))
    archive.append(name)
    archive.append(extra)
    archive.append(contents)
    for field: UInt32 in [0x08074B50, crc, size, size] { archive.appendUInt32(field) }
    let start = archive.count
    archive.appendUInt32(0x02014B50)
    for field: UInt16 in [20, 20, 8, 0, 0, 0] { archive.appendUInt16(field) }
    for field: UInt32 in [crc, size, size] { archive.appendUInt32(field) }
    for field: UInt16 in [UInt16(name.count), UInt16(extra.count), 0, 0, 0] {
        archive.appendUInt16(field)
    }
    archive.appendUInt32(0)
    archive.appendUInt32(0)
    archive.append(name)
    archive.append(extra)
    let directorySize = archive.count - start
    archive.appendUInt32(0x06054B50)
    for field: UInt16 in [0, 0, 1, 1] { archive.appendUInt16(field) }
    archive.appendUInt32(UInt32(directorySize))
    archive.appendUInt32(UInt32(start))
    archive.appendUInt16(0)
    return archive
}

/// Which field of the data descriptor to falsify, by its offset.
enum Lie: Int, CaseIterable, Sendable {
    case crc = 4, compressedSize = 8, uncompressedSize = 12
}

@Suite("Streaming limits and hostile input")
struct StreamingLimitTests {
    @Test("A data descriptor that lies about one field is refused", arguments: Lie.allCases)
    func lyingDescriptor(lie: Lie) async throws {
        let entry = ZIPEntry(path: "a", data: Data(repeating: 9, count: 4000), method: .deflated)
        var bytes = [UInt8](try await streamArchive([entry], zip64: .never))
        let signature: [UInt8] = [0x50, 0x4B, 0x07, 0x08]
        let at = try #require(bytes.indices.dropLast(3).first {
            Array(bytes[$0..<$0 + 4]) == signature
        })
        bytes[at + lie.rawValue] ^= 1
        let archive = Data(bytes)
        if lie == .crc {
            await #expect(throws: ZIPError.self) {
                _ = try await sequentialRead(archive, chunk: 64)
            }
        } else {
            await #expect(throws: ZIPError.malformedHeader) {
                _ = try await sequentialRead(archive, chunk: 64)
            }
        }
    }

    @Test("Duplicate names are delivered as two entries, each with its own contents")
    func duplicateNames() async throws {
        let entries = [
            ZIPEntry(path: "same", data: Data("first".utf8)),
            ZIPEntry(path: "same", data: Data("second".utf8)),
        ]
        let archive = try await streamArchive(entries)
        let expected = entries.map { ReadEntry(path: $0.path, data: $0.data) }
        let read = try await sequentialRead(archive, chunk: 11)
        #expect(read.entries == expected)
        #expect(read.directory.map(\.path) == ["same", "same"])

        let random = try await ZIPArchive(source: ZIPDataSource(archive))
        var bodies: [Data] = []
        for header in random.entries { bodies.append(try await collect(random.body(of: header))) }
        #expect(bodies == entries.map(\.data))
    }

    @Test("The longest name and extra field a header can hold are read", arguments: [1, 4096])
    func longestHeader(chunk: Int) async throws {
        let name = Data(repeating: UInt8(ascii: "n"), count: 0xFFFF)
        var extra = Data()
        extra.appendUInt16(0x9999)
        extra.appendUInt16(0xFFFF - 4)
        extra.append(Data(count: 0xFFFF - 4))
        let archive = descriptorArchive(name: name, extra: extra, contents: Data("hi".utf8))

        let read = try await sequentialRead(archive, chunk: chunk)
        #expect(read.entries.map(\.path.utf8.count) == [0xFFFF])
        #expect(read.entries.first?.data == Data("hi".utf8))
        let random = try await ZIPArchive(source: ZIPDataSource(archive))
        #expect(random.entries.first?.path.utf8.count == 0xFFFF)
    }

    @Test("The writer takes a 65,535-byte path and refuses one byte more")
    func longestPath() async throws {
        let path = String(repeating: "p", count: 0xFFFF)
        let archive = try await streamArchive([ZIPEntry(path: path, data: Data("x".utf8))])
        #expect(try await sequentialRead(archive, chunk: 999).entries.map(\.path) == [path])

        let writer = ZIPStreamWriter(to: ZIPDataSink())
        await #expect(throws: ZIPStreamError.writerState("unusable path")) {
            try await writer.beginEntry(ZIPEntryHeader(path: path + "p"))
        }
    }

    @Test("Every chunk size up to the whole archive gives the same entries")
    func everyChunkSize() async throws {
        let entries = [
            ZIPEntry(path: "s", data: Data("stored contents".utf8)),
            ZIPEntry(path: "d", data: Data(repeating: 0x41, count: 3000), method: .deflated),
        ]
        let expected = entries.map { ReadEntry(path: $0.path, data: $0.data) }
        for archive in [try ZIPWriter.write(entries: entries), try await streamArchive(entries)] {
            for chunk in 1...archive.count {
                #expect(try await sequentialRead(archive, chunk: chunk).entries == expected,
                        "chunk \(chunk)")
            }
        }
    }

    @Test("Without ZIP64, a declared size past 4 GiB is refused at once")
    func declaredPastFourGiB() async throws {
        let writer = ZIPStreamWriter(to: ZIPDataSink(), options: .init(zip64: .never))
        await #expect(throws: ZIPStreamError.sizeExceedsZip64Policy) {
            try await writer.beginEntry(ZIPEntryHeader(
                path: "a", method: .stored, crc32: 0, uncompressedSize: 0xFFFF_FFFF))
        }
    }

    @Test("Without ZIP64, contents that grow past 4 GiB are refused",
          arguments: [CompressionMethod.stored, .deflated])
    func grownPastFourGiB(method: CompressionMethod) async throws {
        let writer = ZIPStreamWriter(to: CountingSink(), options: .init(zip64: .never))
        try await writer.beginEntry(ZIPEntryHeader(path: "a", method: method), level: .fast)
        let block = Data(count: 1 << 23)
        // 511 blocks stay under the limit; the 512th reaches 4 GiB.
        for _ in 0..<511 { try await writer.write(block) }
        await #expect(throws: ZIPStreamError.sizeExceedsZip64Policy) {
            try await writer.write(block)
        }
        await #expect(throws: ZIPStreamError.writerState("an earlier call failed")) {
            try await writer.endEntry()
        }
    }

    @Test("Without ZIP64, more entries than the end record counts are refused")
    func tooManyEntries() async throws {
        let writer = ZIPStreamWriter(
            to: CountingSink(), options: .init(zip64: .never, maxEntryCount: 70_000))
        for index in 0..<0xFFFF {
            try await writer.beginEntry(ZIPEntryHeader(path: "\(index)", method: .stored))
            try await writer.endEntry()
        }
        await #expect(throws: ZIPStreamError.sizeExceedsZip64Policy) { try await writer.finish() }
    }
}

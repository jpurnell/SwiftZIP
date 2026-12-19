import Foundation
import Testing
@testable import SwiftZIP

struct ReadEntry: Equatable {
    var path: String
    var data = Data()
}

/// Reads a whole archive through the sequential reader.
func sequentialRead(
    _ archive: Data, chunk: Int, limits: ZIPLimits = .default, unverified: Bool = false
) async throws -> (entries: [ReadEntry], directory: [ZIPEntryHeader]) {
    var entries: [ReadEntry] = []
    var directory: [ZIPEntryHeader] = []
    for try await event in ZIPStreamReader(
        Chunked(archive, chunk), limits: limits, acceptUnverifiedLocalHeaders: unverified) {
        switch event {
        case .entryStart(let header): entries.append(ReadEntry(path: header.path))
        case .data(let data): entries[entries.count - 1].data.append(data)
        case .entryEnd: break
        case .directory(let summary): directory = summary.entries
        }
    }
    return (entries, directory)
}

@Suite("ZIPStreamReader")
struct ZIPStreamReaderTests {
    static let pipes = ["infozip-pipe.zip", "infozip-stored-pipe.zip", "python-zip64-pipe.zip"]

    static func sample() throws -> (entries: [ZIPEntry], archive: Data) {
        let entries = [
            ZIPEntry(path: "stored.txt", data: Data("stored contents".utf8)),
            ZIPEntry(path: "deflated.txt", data: Data(repeating: 0x41, count: 20_000),
                     method: .deflated),
            ZIPEntry.directory("dir/"),
            ZIPEntry(path: "empty", data: Data()),
        ]
        return (entries, try ZIPWriter.write(entries: entries))
    }

    @Test("Archives written to a pipe read at any chunk size", arguments: pipes,
          [1, 7, 4096, 1 << 20])
    func pipeArchives(name: String, chunk: Int) async throws {
        let read = try await sequentialRead(try fixtureData(name, in: "streaming"), chunk: chunk)
        let a = try fixtureData("a.txt", in: "streaming")
        let random = try fixtureData("random.bin", in: "streaming")
        #expect(read.entries.first == ReadEntry(path: "a.txt", data: a))
        #expect(read.entries.dropFirst().first == ReadEntry(path: "random.bin", data: random))
        #expect(read.directory.map(\.path) == read.entries.map(\.path))
    }

    @Test("Agrees with the eager reader", arguments: [1, 29, 30, 31, 100_000])
    func matchesEager(chunk: Int) async throws {
        let sample = try Self.sample()
        let read = try await sequentialRead(sample.archive, chunk: chunk)
        #expect(read.entries == sample.entries.map { ReadEntry(path: $0.path, data: $0.data) })
        #expect(read.directory.count == 4)
    }

    @Test("Truncation at every byte is reported", arguments: pipes + ["written"])
    func truncation(name: String) async throws {
        let archive = name == "written"
            ? try ZIPWriter.write(entries: [ZIPEntry(path: "a", data: Data("abc".utf8))])
            : try fixtureData(name, in: "streaming")
        for length in stride(from: 0, to: archive.count, by: archive.count > 1000 ? 7 : 1) {
            await #expect(throws: (any Error).self, "length \(length)") {
                _ = try await sequentialRead(archive.prefix(length), chunk: 64)
            }
        }
        await #expect(throws: ZIPError.truncated) {
            _ = try await sequentialRead(archive.dropLast(), chunk: 64)
        }
    }

    @Test("A central directory that disagrees is reported")
    func mismatch() async throws {
        var bytes = [UInt8](try Self.sample().archive)
        // Rename the first entry in its local header only.
        bytes[30] = UInt8(ascii: "S")
        await #expect(throws: ZIPStreamError.directoryMismatch(path: "stored.txt")) {
            _ = try await sequentialRead(Data(bytes), chunk: 50)
        }
        let read = try await sequentialRead(Data(bytes), chunk: 50, unverified: true)
        #expect(read.entries.first?.path == "Stored.txt")
    }

    @Test("An entry the directory leaves out is reported")
    func hiddenEntry() async throws {
        let hidden = try ZIPWriter.write(entries: [ZIPEntry(path: "evil", data: Data("x".utf8))])
        let shown = try ZIPWriter.write(entries: [ZIPEntry(path: "good", data: Data("y".utf8))])
        // The first archive's local entry, then a whole second archive.
        let smuggled = hidden.prefix(30 + 4 + 1) + shown
        await #expect(throws: ZIPStreamError.self) {
            _ = try await sequentialRead(smuggled, chunk: 16)
        }
    }

    @Test("Bytes after the end record, or before the first entry, are refused")
    func surroundings() async throws {
        let archive = try Self.sample().archive
        await #expect(throws: ZIPError.invalidSignature) {
            _ = try await sequentialRead(archive + Data([0]), chunk: 33)
        }
        await #expect(throws: ZIPError.invalidSignature) {
            _ = try await sequentialRead(Data("MZ stub".utf8) + archive, chunk: 33)
        }
    }

    @Test("Limits apply with and without declared sizes")
    func limits() async throws {
        let declared = try Self.sample().archive
        let undeclared = try fixtureData("infozip-pipe.zip", in: "streaming")
        for archive in [declared, undeclared] {
            await #expect(throws: ZIPError.self) {
                _ = try await sequentialRead(
                    archive, chunk: 100, limits: ZIPLimits(maxEntryUncompressedSize: 1000))
            }
            await #expect(throws: ZIPError.self) {
                _ = try await sequentialRead(
                    archive, chunk: 100, limits: ZIPLimits(maxTotalUncompressedSize: 2900))
            }
            await #expect(throws: ZIPError.self) {
                _ = try await sequentialRead(
                    archive, chunk: 100, limits: ZIPLimits(maxEntryCount: 1))
            }
        }
    }

    @Test("A descriptor-like run inside a stored entry is not taken for its end")
    func falseDescriptor() async throws {
        var contents = Data("before".utf8)
        contents.append(contentsOf: [0x50, 0x4B, 0x07, 0x08, 1, 2, 3, 4, 6, 0, 0, 0, 6, 0, 0, 0])
        contents.append(Data("after".utf8))
        var archive = Data()
        archive.appendUInt32(0x04034B50)
        for field: UInt16 in [20, 8, 0, 0, 0] { archive.appendUInt16(field) }
        for field: UInt32 in [0, 0, 0] { archive.appendUInt32(field) }
        archive.appendUInt16(1)
        archive.appendUInt16(0)
        archive.append(Data("f".utf8))
        archive.append(contents)
        let descriptorStart = archive.count
        archive.appendUInt32(0x08074B50)
        archive.appendUInt32(CRC32.calculate(contents))
        archive.appendUInt32(UInt32(contents.count))
        archive.appendUInt32(UInt32(contents.count))
        let directoryStart = archive.count
        archive.appendUInt32(0x02014B50)
        for field: UInt16 in [20, 20, 8, 0, 0, 0] { archive.appendUInt16(field) }
        archive.appendUInt32(CRC32.calculate(contents))
        archive.appendUInt32(UInt32(contents.count))
        archive.appendUInt32(UInt32(contents.count))
        for field: UInt16 in [1, 0, 0, 0, 0] { archive.appendUInt16(field) }
        archive.appendUInt32(0)
        archive.appendUInt32(0)
        archive.append(Data("f".utf8))
        let directorySize = archive.count - directoryStart
        archive.appendUInt32(0x06054B50)
        for field: UInt16 in [0, 0, 1, 1] { archive.appendUInt16(field) }
        archive.appendUInt32(UInt32(directorySize))
        archive.appendUInt32(UInt32(directoryStart))
        archive.appendUInt16(0)

        for chunk in [1, 13, 4096] {
            let read = try await sequentialRead(archive, chunk: chunk)
            #expect(read.entries == [ReadEntry(path: "f", data: contents)])
        }

        // The same entry with an unsigned descriptor has no findable end.
        var unsigned = archive
        unsigned.removeSubrange(descriptorStart..<descriptorStart + 4)
        await #expect(throws: ZIPStreamError.unsignedDescriptorOnStoredEntry) {
            _ = try await sequentialRead(unsigned, chunk: 13)
        }
    }

    @Test("Progress counts the archive and its contents")
    func progress() async throws {
        let sample = try Self.sample()
        let log = ProgressLog()
        for try await _ in ZIPStreamReader(Chunked(sample.archive, 64), progress: log.record) {}
        #expect(await log.last() == ZIPProgress(
            bytesRead: UInt64(sample.archive.count), bytesProduced: 20_015, entriesCompleted: 4))
    }

    @Test("A cancelled task stops reading")
    func cancellation() async throws {
        let archive = try Self.sample().archive
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            _ = try await sequentialRead(archive, chunk: 8)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}

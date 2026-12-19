import Foundation
import Testing
@testable import SwiftZIP

private struct SinkFailure: Error, Equatable {}

private actor FailingSink: ZIPByteSink {
    func write(_ data: Data) async throws { throw SinkFailure() }
}

/// Writes `entries` through the streaming writer, `chunk` bytes at a time.
func streamArchive(
    _ entries: [ZIPEntry], chunk: Int = 1000,
    zip64: ZIPStreamWriter.ZIP64Policy = .automatic, declareStored: Bool = false
) async throws -> Data {
    let sink = ZIPDataSink()
    let writer = ZIPStreamWriter(to: sink, options: .init(zip64: zip64))
    for entry in entries {
        let declare = declareStored && entry.method == .stored
        try await writer.beginEntry(ZIPEntryHeader(
            path: entry.path, method: entry.method, modificationDate: entry.modificationDate,
            unixPermissions: entry.unixPermissions,
            crc32: declare ? CRC32.calculate(entry.data) : nil,
            uncompressedSize: declare ? UInt64(entry.data.count) : nil))
        for try await piece in Chunked(entry.data, chunk) {
            try await writer.write(piece)
        }
        try await writer.endEntry()
    }
    try await writer.finish()
    return await sink.data
}

@Suite("ZIPStreamWriter")
struct ZIPStreamWriterTests {
    static let entries = [
        ZIPEntry(path: "text.txt", data: Data(String(repeating: "streamed ", count: 5000).utf8),
                 method: .deflated, modificationDate: Date(timeIntervalSince1970: 1_700_000_000),
                 unixPermissions: 0o600),
        ZIPEntry(path: "stored-ü.bin", data: Data((0..<3000).map { UInt8(truncatingIfNeeded: $0) })),
        ZIPEntry.directory("dir/"),
        ZIPEntry(path: "empty", data: Data(), method: .deflated),
    ]

    @Test("Every reader in this package reads the result",
          arguments: [ZIPStreamWriter.ZIP64Policy.automatic, .always, .never], [false, true])
    func roundTrip(zip64: ZIPStreamWriter.ZIP64Policy, declare: Bool) async throws {
        let archive = try await streamArchive(Self.entries, zip64: zip64, declareStored: declare)
        let expected = Self.entries.map { ReadEntry(path: $0.path, data: $0.data) }

        let eager = try ZIPReader.read(from: archive)
        #expect(eager.map { ReadEntry(path: $0.path, data: $0.data) } == expected)
        #expect(eager.first?.unixPermissions == 0o600)
        #expect(eager.first?.modificationDate == Date(timeIntervalSince1970: 1_700_000_000))

        #expect(try await sequentialRead(archive, chunk: 77).entries == expected)

        let random = try await ZIPArchive(source: ZIPDataSource(archive))
        #expect(random.entries.map(\.path) == expected.map(\.path))
        for (header, entry) in zip(random.entries, Self.entries) {
            #expect(try await collect(random.body(of: header)) == entry.data)
        }
    }

    @Test("Calls out of order throw, and a failed writer stays failed")
    func misuse() async throws {
        let writer = ZIPStreamWriter(to: ZIPDataSink())
        await #expect(throws: ZIPStreamError.writerState("no entry is open")) {
            try await writer.write(Data("x".utf8))
        }
        await #expect(throws: ZIPStreamError.writerState("an earlier call failed")) {
            try await writer.finish()
        }
        let finished = ZIPStreamWriter(to: ZIPDataSink())
        try await finished.finish()
        await #expect(throws: ZIPStreamError.writerState("the archive is finished")) {
            try await finished.finish()
        }
    }

    @Test("Declared values that do not match the contents are refused")
    func wrongDeclaration() async throws {
        let writer = ZIPStreamWriter(to: ZIPDataSink())
        try await writer.beginEntry(ZIPEntryHeader(
            path: "a", method: .stored, crc32: 1, uncompressedSize: 1))
        try await writer.write(Data("a".utf8))
        await #expect(throws: ZIPStreamError.self) { try await writer.endEntry() }
    }

    @Test("A sink's error comes through and ends the writer")
    func failingSink() async throws {
        let writer = ZIPStreamWriter(to: FailingSink())
        await #expect(throws: SinkFailure()) {
            try await writer.beginEntry(ZIPEntryHeader(path: "a"))
        }
        await #expect(throws: ZIPStreamError.self) { try await writer.finish() }
    }

    @Test("Progress counts contents taken and archive bytes written")
    func progress() async throws {
        let log = ProgressLog()
        let sink = ZIPDataSink()
        let writer = ZIPStreamWriter(to: sink, options: .init(progress: log.record))
        try await writer.beginEntry(ZIPEntryHeader(path: "a"))
        try await writer.write(Data(count: 10_000))
        try await writer.endEntry()
        try await writer.finish()
        #expect(await log.last() == ZIPProgress(
            bytesRead: 10_000, bytesProduced: UInt64(await sink.data.count), entriesCompleted: 1))
    }

    @Test("Dates past what the format holds do not trap", arguments: [
        Date.distantFuture, Date.distantPast, Date(timeIntervalSince1970: 4_000_000_000),
    ])
    func extremeDates(date: Date) async throws {
        let entry = ZIPEntry(path: "a", data: Data("a".utf8), modificationDate: date)
        #expect(try ZIPReader.read(from: ZIPWriter.write(entries: [entry])).count == 1)
        #expect(try ZIPReader.read(from: await streamArchive([entry])).count == 1)
    }

    @Test("Files are sources and sinks")
    func files() async throws {
        let directory = FileManager.default.temporaryDirectory.standardizedFileURL
        let url = directory.appendingPathComponent("swiftzip-\(UUID().uuidString).zip")
        defer { try? FileManager.default.removeItem(at: url) }
        let sink = try ZIPFileSink(url: url)
        let writer = ZIPStreamWriter(to: sink)
        try await writer.beginEntry(ZIPEntryHeader(path: "a"))
        try await writer.write(Data(repeating: 7, count: 200_000))
        try await writer.endEntry()
        try await writer.finish()
        try await sink.close()

        let source = try ZIPFileSource(url: url)
        let archive = try await ZIPArchive(source: source)
        let first = try #require(archive.entries.first)
        #expect(try await collect(archive.body(of: first)) == Data(repeating: 7, count: 200_000))
        var names: [String] = []
        for try await event in ZIPStreamReader(source.chunks(size: 100)) {
            if case .entryStart(let header) = event { names.append(header.path) }
        }
        #expect(names == ["a"])
    }
}

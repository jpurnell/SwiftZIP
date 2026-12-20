import Foundation
import Testing
@testable import SwiftZIP

/// Runs `body` in a task that is already cancelled.
private func cancelled(_ body: @escaping @Sendable () async throws -> Void) async throws {
    try await Task {
        withUnsafeCurrentTask { $0?.cancel() }
        try await body()
    }.value
}

/// Reads until `trigger` accepts an element, cancels the task, and reads on. Nothing more
/// may be delivered after that.
private func cancelMidway<S: AsyncSequence & Sendable>(
    _ sequence: S, when trigger: @escaping @Sendable (S.Element) -> Bool
) async throws {
    try await Task {
        for try await element in sequence {
            if Task.isCancelled {
                Issue.record("an element was delivered after cancellation")
                break
            }
            if trigger(element) { withUnsafeCurrentTask { $0?.cancel() } }
        }
    }.value
}

enum WriterCall: CaseIterable, Sendable {
    case beginEntry, write, endEntry, finish

    /// Brings a writer to where this call is the next one in order.
    func prepare(_ writer: ZIPStreamWriter) async throws {
        guard self == .write || self == .endEntry else { return }
        try await writer.beginEntry(ZIPEntryHeader(path: "a"))
    }

    func run(_ writer: ZIPStreamWriter) async throws {
        switch self {
        case .beginEntry: try await writer.beginEntry(ZIPEntryHeader(path: "a"))
        // Small enough that the compressor gives nothing back yet.
        case .write: try await writer.write(Data("x".utf8))
        case .endEntry: try await writer.endEntry()
        case .finish: try await writer.finish()
        }
    }
}

@Suite("Streaming cancellation")
struct StreamingCancellationTests {
    private static let large = Data(count: 3_000_000)

    @Test("Every writer call honours cancellation and ends the writer",
          arguments: WriterCall.allCases)
    func writer(call: WriterCall) async throws {
        let writer = ZIPStreamWriter(to: ZIPDataSink())
        try await call.prepare(writer)
        await #expect(throws: CancellationError.self) {
            try await cancelled { try await call.run(writer) }
        }
        await #expect(throws: ZIPStreamError.writerState("an earlier call failed")) {
            try await writer.finish()
        }
    }

    @Test("The sequential reader stops in the middle of an entry")
    func reader() async throws {
        let archive = try ZIPWriter.write(entries: [
            ZIPEntry(path: "zeros", data: Self.large, method: .deflated)])
        await #expect(throws: CancellationError.self) {
            try await cancelMidway(ZIPStreamReader(Chunked(archive, archive.count))) {
                if case .data = $0 { return true }
                return false
            }
        }
    }

    @Test("Gzip decompression stops with input still buffered")
    func gzipDecompress() async throws {
        // Data that does not shrink, so most of the member is still waiting after one piece.
        let member = try GzipMember.compress(incompressible(3_000_000))
        await #expect(throws: CancellationError.self) {
            try await cancelMidway(GzipStream.decompress(Chunked(member, member.count))) { _ in true }
        }
    }

    @Test("Gzip compression stops in the middle")
    func gzipCompress() async throws {
        let source = Repeated(block: incompressible(100_000), times: 30)
        await #expect(throws: CancellationError.self) {
            try await cancelMidway(GzipStream.compress(source)) { _ in true }
        }
    }

    @Test("A random-access body stops in the middle")
    func archiveBody() async throws {
        let data = try ZIPWriter.write(entries: [
            ZIPEntry(path: "zeros", data: Self.large, method: .deflated)])
        let archive = try await ZIPArchive(source: ZIPDataSource(data))
        let first = try #require(archive.entries.first)
        await #expect(throws: CancellationError.self) {
            try await cancelMidway(archive.body(of: first)) { _ in true }
        }
    }

    @Test("Opening an archive honours cancellation")
    func archiveOpen() async throws {
        let data = try ZIPWriter.write(entries: [ZIPEntry(path: "a", data: Data("a".utf8))])
        await #expect(throws: CancellationError.self) {
            try await cancelled { _ = try await ZIPArchive(source: ZIPDataSource(data)) }
        }
    }
}

@Suite("Streaming source and sink failures")
struct StreamingFailureTests {
    @Test("A source that fails inside an entry is passed through by the reader")
    func readerSource() async throws {
        let archive = try ZIPWriter.write(entries: [
            ZIPEntry(path: "a", data: incompressible(10_000))])
        let source = Failing(data: archive, good: 5000, size: 512)
        var pieces = 0
        await #expect(throws: SourceFailure()) {
            for try await event in ZIPStreamReader(source) {
                if case .data = event { pieces += 1 }
            }
        }
        #expect(pieces > 0, "the failure must come after some of the entry")
    }

    @Test("A source that fails is passed through by both gzip directions")
    func gzipSource() async throws {
        let member = try GzipMember.compress(incompressible(10_000))
        await #expect(throws: SourceFailure()) {
            _ = try await collect(GzipStream.decompress(
                Failing(data: member, good: 5000, size: 512)))
        }
        await #expect(throws: SourceFailure()) {
            _ = try await collect(GzipStream.compress(
                Failing(data: member, good: 5000, size: 512)))
        }
    }

    @Test("A source that fails while an entry is written leaves no way to a whole archive")
    func writerSource() async throws {
        let writer = ZIPStreamWriter(to: ZIPDataSink())
        try await writer.beginEntry(ZIPEntryHeader(path: "a"))
        await #expect(throws: SourceFailure()) {
            for try await chunk in Failing(data: incompressible(10_000), good: 5000, size: 512) {
                try await writer.write(chunk)
            }
        }
        await #expect(throws: ZIPStreamError.writerState("an entry is still open")) {
            try await writer.finish()
        }
    }

    @Test("A sink that fails at any write ends the writer", arguments: [1, 2, 3])
    func midway(accepted: Int) async throws {
        // One stored entry is four writes: header, contents, descriptor, directory.
        let writer = ZIPStreamWriter(to: FlakySink(accepting: accepted))
        await #expect(throws: SinkFailure()) {
            try await writer.beginEntry(ZIPEntryHeader(path: "a", method: .stored))
            try await writer.write(Data("contents".utf8))
            try await writer.endEntry()
            try await writer.finish()
        }
        await #expect(throws: ZIPStreamError.writerState("an earlier call failed")) {
            try await writer.finish()
        }
    }
}

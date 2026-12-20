import Foundation
import Testing
@testable import SwiftZIP

/// Far above what streaming holds, far below what keeping a 512 MiB stream would take.
private let allowedGrowth: UInt64 = 200 << 20
private let blocks = 512

@Suite("Streaming back-pressure and memory", .serialized)
struct StreamingMemoryTests {
    @Test("A sink that does not return holds the writer")
    func slowSink() async throws {
        let sink = GatedSink()
        let writer = ZIPStreamWriter(to: sink)
        let write = Task { () -> Int in
            try await writer.beginEntry(ZIPEntryHeader(path: "a"))
            return 1
        }
        while await sink.arrivals == 0 { await Task.yield() }
        // The writer is inside the sink, so a second call overlaps and is refused.
        await #expect(throws: ZIPStreamError.writerState("calls overlapped")) {
            try await writer.write(Data("x".utf8))
        }
        await sink.open()
        #expect(try await write.value == 1)
    }

    @Test("The reader pulls only what the next event needs")
    func lazyReader() async throws {
        let archive = try ZIPWriter.write(entries: [
            ZIPEntry(path: "a", data: incompressible(1_000_000))])
        let source = PullCounter(archive, chunk: 1024)
        var produced = 0
        for try await event in ZIPStreamReader(source.chunks) {
            if case .data(let piece) = event { produced += piece.count }
            let pulled = await source.bytes
            // At most the header and the chunk in hand beyond what has been delivered.
            #expect(pulled <= produced + 4096 || produced == 1_000_000)
        }
        #expect(produced == 1_000_000)
    }

    @Test("Gzip pulls only what the next piece needs", arguments: [true, false])
    func lazyGzip(decompressing: Bool) async throws {
        let plain = incompressible(1_000_000)
        let input = decompressing ? try GzipMember.compress(plain) : plain
        let source = PullCounter(input, chunk: 1024)
        if decompressing {
            var iterator = GzipStream.decompress(source.chunks).makeAsyncIterator()
            _ = try #require(try await iterator.next())
        } else {
            var iterator = GzipStream.compress(source.chunks).makeAsyncIterator()
            _ = try #require(try await iterator.next())
        }
        // One piece of output must not cost the whole input.
        #expect(await source.bytes < 300_000)
    }

    @Test("A 512 MiB gzip round trip holds a fraction of it")
    func gzipMemory() async throws {
        let block = incompressible(1 << 20)
        let baseline = try residentBytes()
        var peak = baseline
        var total = 0
        let pieces = GzipStream.decompress(
            GzipStream.compress(Repeated(block: block, times: blocks), level: .fast))
        for try await piece in pieces {
            total += piece.count
            peak = max(peak, try residentBytes())
        }
        #expect(total == blocks << 20)
        #expect(peak - baseline < allowedGrowth, "grew \((peak - baseline) >> 20) MiB")
    }

    @Test("A 512 MiB ZIP entry written into a reader holds a fraction of it")
    func zipMemory() async throws {
        let block = incompressible(1 << 20)
        let baseline = try residentBytes()
        let pipe = BytePipe()
        let writing = Task {
            let writer = ZIPStreamWriter(to: pipe)
            try await writer.beginEntry(ZIPEntryHeader(path: "a"), level: .fast)
            for try await chunk in Repeated(block: block, times: blocks) {
                try await writer.write(chunk)
            }
            try await writer.endEntry()
            try await writer.finish()
            await pipe.close()
        }
        var peak = baseline
        var total = 0
        for try await event in ZIPStreamReader(pipe.chunks) {
            guard case .data(let piece) = event else { continue }
            total += piece.count
            peak = max(peak, try residentBytes())
        }
        try await writing.value
        #expect(total == blocks << 20)
        #expect(peak - baseline < allowedGrowth, "grew \((peak - baseline) >> 20) MiB")
    }
}

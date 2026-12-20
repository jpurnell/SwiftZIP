import Foundation
import Testing
@testable import SwiftZIP

/// What streaming may add to the process, whatever the length of the stream.
private let allowedGrowth: UInt64 = 32 << 20

@Suite("Streaming back-pressure", .serialized)
struct StreamingBackPressureTests {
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

    @Test("A sink that stalls inside an entry stops the source being read")
    func stalledSink() async throws {
        let chunk = 1 << 16
        let source = PullCounter(incompressible(8 << 20), chunk: chunk)
        // The header goes through; the first piece of the contents does not come back.
        let sink = GatedSink(passing: 1)
        let writer = ZIPStreamWriter(to: sink)
        let writing = Task {
            try await writer.beginEntry(ZIPEntryHeader(path: "a", method: .stored))
            for try await piece in source.chunks { try await writer.write(piece) }
            try await writer.endEntry()
            try await writer.finish()
        }
        while await sink.arrivals < 2 { await Task.yield() }
        try await Task.sleep(for: .milliseconds(200))
        #expect(await source.bytes == chunk)
        await sink.open()
        try await writing.value
        #expect(await source.bytes == 8 << 20)
    }

    @Test("A consumer that stalls holds back the source, through writer, pipe and reader")
    func stalledConsumer() async throws {
        let total = 8 << 20
        let source = PullCounter(incompressible(total), chunk: 1 << 16)
        let pipe = BytePipe()
        let writing = Task {
            let writer = ZIPStreamWriter(to: pipe)
            try await writer.beginEntry(ZIPEntryHeader(path: "a"))
            for try await piece in source.chunks { try await writer.write(piece) }
            try await writer.endEntry()
            try await writer.finish()
            await pipe.close()
        }
        var consumed = 0
        var stalls = 0
        for try await event in ZIPStreamReader(pipe.chunks) {
            guard case .data(let piece) = event else { continue }
            consumed += piece.count
            // Long enough for anything not held back to take the whole input.
            if stalls < 3 {
                stalls += 1
                try await Task.sleep(for: .milliseconds(200))
            }
            let lead = await source.bytes - consumed
            #expect(lead <= 1 << 20, "source is \(lead) bytes ahead")
        }
        try await writing.value
        #expect(consumed == total)
    }

    @Test("A slow consumer holds back the source through gzip and back")
    func gzipChain() async throws {
        let total = 8 << 20
        let source = PullCounter(incompressible(total), chunk: 1 << 16)
        var consumed = 0
        for try await piece in GzipStream.decompress(GzipStream.compress(source.chunks)) {
            consumed += piece.count
            let lead = await source.bytes - consumed
            #expect(lead <= 1 << 20, "source is \(lead) bytes ahead")
        }
        #expect(consumed == total)
    }
}

#if os(macOS) || os(Linux)
/// Each runs in a process of its own, so that nothing else the tests are doing is measured.
/// The limit is on growth over 512 MiB of data that does not shrink.
@Suite("Streaming memory", .serialized)
struct StreamingMemoryTests {
    @Test("A gzip round trip holds a fraction of the stream")
    func gzipMemory() async {
        await #expect(processExitsWith: .success) {
            let block = incompressible(1 << 20)
            var meter = try MemoryMeter()
            var total = 0
            let pieces = GzipStream.decompress(
                GzipStream.compress(Repeated(block: block, times: 512), level: .fast))
            for try await piece in pieces {
                total += piece.count
                try meter.sample()
            }
            #expect(total == 512 << 20)
            #expect(meter.growth <= allowedGrowth, "grew \(meter.growth >> 20) MiB")
        }
    }

    @Test("A ZIP entry written into a reader holds a fraction of it")
    func zipMemory() async {
        await #expect(processExitsWith: .success) {
            let block = incompressible(1 << 20)
            var meter = try MemoryMeter()
            let pipe = BytePipe()
            let writing = Task {
                let writer = ZIPStreamWriter(to: pipe)
                try await writer.beginEntry(ZIPEntryHeader(path: "a"), level: .fast)
                for try await chunk in Repeated(block: block, times: 512) {
                    try await writer.write(chunk)
                }
                try await writer.endEntry()
                try await writer.finish()
                await pipe.close()
            }
            var total = 0
            for try await event in ZIPStreamReader(pipe.chunks) {
                guard case .data(let piece) = event else { continue }
                total += piece.count
                try meter.sample()
            }
            try await writing.value
            #expect(total == 512 << 20)
            #expect(meter.growth <= allowedGrowth, "grew \(meter.growth >> 20) MiB")
        }
    }

    @Test("A large entry read from a file holds a fraction of it")
    func archiveMemory() async {
        await #expect(processExitsWith: .success) {
            let url = FileManager.default.temporaryDirectory.standardizedFileURL
                .appendingPathComponent("swiftzip-\(UUID().uuidString).zip")
            defer { try? FileManager.default.removeItem(at: url) }
            let block = incompressible(1 << 20)
            var meter = try MemoryMeter()
            let sink = try ZIPFileSink(url: url)
            let writer = ZIPStreamWriter(to: sink)
            try await writer.beginEntry(ZIPEntryHeader(path: "a"), level: .fast)
            for try await chunk in Repeated(block: block, times: 512) {
                try await writer.write(chunk)
                try meter.sample()
            }
            try await writer.endEntry()
            try await writer.finish()
            try await sink.close()

            let archive = try await ZIPArchive(source: ZIPFileSource(url: url))
            let first = try #require(archive.entries.first)
            var total = 0
            for try await piece in archive.body(of: first) {
                total += piece.count
                try meter.sample()
            }
            #expect(total == 512 << 20)
            #expect(meter.growth <= allowedGrowth, "grew \(meter.growth >> 20) MiB at random access")

            total = 0
            for try await event in ZIPStreamReader(try ZIPFileSource(url: url).chunks()) {
                guard case .data(let piece) = event else { continue }
                total += piece.count
                try meter.sample()
            }
            #expect(total == 512 << 20)
            #expect(meter.growth <= allowedGrowth, "grew \(meter.growth >> 20) MiB streaming")
        }
    }
}
#endif

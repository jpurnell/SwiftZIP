import Foundation
@testable import SwiftZIP

struct SinkFailure: Error, Equatable {}
struct SourceFailure: Error, Equatable {}

/// Accepts a number of writes, then fails.
actor FlakySink: ZIPByteSink {
    private var remaining: Int

    init(accepting count: Int) {
        remaining = count
    }

    func write(_ data: Data) async throws {
        guard remaining > 0 else { throw SinkFailure() }
        remaining -= 1
    }
}

/// Keeps nothing but the number of bytes.
actor CountingSink: ZIPByteSink {
    private(set) var count: UInt64 = 0

    func write(_ data: Data) async throws {
        count += UInt64(data.count)
    }
}

/// Takes a number of writes, then holds every one until it is opened.
actor GatedSink: ZIPByteSink {
    private var free: Int
    private var isOpen = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private(set) var arrivals = 0

    init(passing free: Int = 0) {
        self.free = free
    }

    func write(_ data: Data) async throws {
        arrivals += 1
        if free > 0 {
            free -= 1
            return
        }
        guard !isOpen else { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    func open() {
        isOpen = true
        waiting.forEach { $0.resume() }
        waiting = []
    }
}

/// A one-chunk pipe: a write does not return until the reader has taken the chunk before it.
actor BytePipe: ZIPByteSink {
    private var pending: Data?
    private var closed = false
    private var writer: CheckedContinuation<Void, Never>?
    private var reader: CheckedContinuation<Void, Never>?

    func write(_ data: Data) async throws {
        while pending != nil {
            await withCheckedContinuation { writer = $0 }
        }
        pending = data
        reader?.resume()
        reader = nil
    }

    func close() {
        closed = true
        reader?.resume()
        reader = nil
    }

    func take() async -> Data? {
        while pending == nil, !closed {
            await withCheckedContinuation { reader = $0 }
        }
        let data = pending
        pending = nil
        writer?.resume()
        writer = nil
        return data
    }
}

extension BytePipe {
    nonisolated var chunks: AsyncThrowingStream<Data, any Error> {
        AsyncThrowingStream(unfolding: { await self.take() })
    }
}

/// The same block over and over, made only as it is asked for.
struct Repeated: AsyncSequence, Sendable {
    typealias Element = Data
    let block: Data
    let times: Int

    func makeAsyncIterator() -> Iterator { Iterator(block: block, remaining: times) }

    struct Iterator: AsyncIteratorProtocol {
        let block: Data
        var remaining: Int

        mutating func next() async -> Data? {
            guard remaining > 0 else { return nil }
            remaining -= 1
            return block
        }
    }
}

/// Delivers the first `good` bytes of a buffer, then fails.
struct Failing: AsyncSequence, Sendable {
    typealias Element = Data
    let data: Data
    let good: Int
    let size: Int

    func makeAsyncIterator() -> Iterator { Iterator(chunks: Chunked(data.prefix(good), size).makeAsyncIterator()) }

    struct Iterator: AsyncIteratorProtocol {
        var chunks: Chunked.Iterator

        mutating func next() async throws -> Data? {
            guard let chunk = await chunks.next() else { throw SourceFailure() }
            return chunk
        }
    }
}

/// Counts what has been pulled from a buffer.
actor PullCounter {
    private(set) var bytes = 0
    private let data: Data
    private let size: Int

    init(_ data: Data, chunk size: Int) {
        self.data = Data(data)
        self.size = size
    }

    private func next() -> Data? {
        guard bytes < data.count else { return nil }
        let chunk = data.subdata(in: bytes..<min(bytes + size, data.count))
        bytes += chunk.count
        return chunk
    }

    nonisolated var chunks: AsyncThrowingStream<Data, any Error> {
        AsyncThrowingStream(unfolding: { await self.next() })
    }
}

/// Bytes that DEFLATE cannot shrink, the same on every run.
func incompressible(_ count: Int) -> Data {
    var state: UInt64 = 0x9E37_79B9_7F4A_7C15
    var bytes = [UInt8]()
    bytes.reserveCapacity(count)
    for _ in 0..<count {
        state ^= state << 13
        state ^= state >> 7
        state ^= state << 17
        bytes.append(UInt8(truncatingIfNeeded: state))
    }
    return Data(bytes)
}

/// The memory this process holds now, in bytes.
func residentBytes() throws -> UInt64 {
    #if canImport(Darwin)
    var info = proc_taskinfo()
    let size = Int32(MemoryLayout<proc_taskinfo>.size)
    guard proc_pidinfo(getpid(), PROC_PIDTASKINFO, 0, &info, size) == size else {
        throw MemoryUnreadable()
    }
    return info.pti_resident_size
    #else
    let text = try String(contentsOfFile: "/proc/self/statm", encoding: .utf8)
    let fields = text.split(separator: " ")
    guard fields.count > 1, let pages = UInt64(fields[1]) else { throw MemoryUnreadable() }
    return pages * UInt64(getpagesize())
    #endif
}

struct MemoryUnreadable: Error {}

/// The most this process has grown by since the meter was made.
struct MemoryMeter {
    private let baseline: UInt64
    private var peak: UInt64

    init() throws {
        baseline = try residentBytes()
        peak = baseline
    }

    var growth: UInt64 { peak - baseline }

    mutating func sample() throws {
        peak = max(peak, try residentBytes())
    }
}

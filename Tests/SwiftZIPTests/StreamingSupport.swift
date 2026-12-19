import Foundation
@testable import SwiftZIP

/// A buffer delivered in fixed-size chunks, as a pipe or socket would.
struct Chunked: AsyncSequence, Sendable {
    typealias Element = Data
    let data: Data
    let size: Int

    init(_ data: Data, _ size: Int) {
        self.data = Data(data)
        self.size = Swift.max(1, size)
    }

    func makeAsyncIterator() -> Iterator { Iterator(data: data, size: size) }

    struct Iterator: AsyncIteratorProtocol {
        let data: Data
        let size: Int
        var offset = 0

        mutating func next() async -> Data? {
            guard offset < data.count else { return nil }
            let end = offset + Swift.min(size, data.count - offset)
            defer { offset = end }
            return data.subdata(in: offset..<end)
        }
    }
}

struct MissingFixture: Error {}

func fixtureData(_ name: String, in folder: String) throws -> Data {
    guard let root = Bundle.module.resourceURL else { throw MissingFixture() }
    return try Data(contentsOf: root.appendingPathComponent("Fixtures/\(folder)/\(name)"))
}

func collect<S: AsyncSequence>(_ sequence: S) async throws -> Data where S.Element == Data {
    var all = Data()
    for try await chunk in sequence { all.append(chunk) }
    return all
}

/// Collects progress reports from a synchronous callback.
struct ProgressLog: Sendable {
    private let stream: AsyncStream<ZIPProgress>
    private let continuation: AsyncStream<ZIPProgress>.Continuation

    init() {
        (stream, continuation) = AsyncStream.makeStream()
    }

    @Sendable func record(_ progress: ZIPProgress) {
        continuation.yield(progress)
    }

    /// The most recent report. Call once, after the work being watched has finished.
    func last() async -> ZIPProgress? {
        continuation.finish()
        var last: ZIPProgress?
        for await progress in stream { last = progress }
        return last
    }
}

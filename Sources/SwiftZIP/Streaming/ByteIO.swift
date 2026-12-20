import Foundation

/// Somewhere bytes can be read from at any offset, such as a file or a buffer.
public protocol ZIPByteSource: Sendable {
    /// The total number of bytes.
    var length: UInt64 { get }

    /// Returns up to `count` bytes starting at `offset`; fewer only at the end.
    func read(at offset: UInt64, count: Int) async throws -> Data
}

/// Somewhere bytes can be written in order, with no seeking back, such as a pipe or a socket.
public protocol ZIPByteSink: Sendable {
    /// Appends `data`. Returning late slows the writer down.
    func write(_ data: Data) async throws
}

/// A buffer in memory as a ``ZIPByteSource``.
public struct ZIPDataSource: ZIPByteSource {
    private let data: Data

    /// Creates a source over `data`.
    public init(_ data: Data) {
        self.data = Data(data)
    }

    /// The size of the buffer.
    public var length: UInt64 { UInt64(data.count) }

    /// Bytes from the buffer.
    public func read(at offset: UInt64, count: Int) async throws -> Data {
        guard count > 0, let start = Int(exactly: offset), start < data.count else { return Data() }
        return data.subdata(in: start..<start + min(count, data.count - start))
    }
}

/// Runs `body` and releases what Foundation autoreleased in it.
///
/// A long asynchronous loop may never drain the pool it runs in, so without this each read
/// of a file stays in memory until the loop ends. Linux has no autorelease pools.
private func drained<Result>(_ body: () throws -> Result) rethrows -> Result {
    #if canImport(ObjectiveC)
    try autoreleasepool(invoking: body)
    #else
    try body()
    #endif
}

/// A file as a ``ZIPByteSource``, and as a sequence of chunks.
public actor ZIPFileSource: ZIPByteSource {
    /// The size of the file when it was opened.
    public nonisolated let length: UInt64
    private let handle: FileHandle

    /// Opens the file at `url` for reading.
    public init(url: URL) throws {
        let handle = try FileHandle(forReadingFrom: url)
        length = try handle.seekToEnd()
        self.handle = handle
    }

    /// Bytes from the file.
    public func read(at offset: UInt64, count: Int) async throws -> Data {
        guard count > 0, offset < length else { return Data() }
        try handle.seek(toOffset: offset)
        return try drained { try handle.read(upToCount: count) ?? Data() }
    }

    /// The file's contents in order, `size` bytes at a time.
    public nonisolated func chunks(size: Int = 64 * 1024) -> ZIPSourceChunks {
        ZIPSourceChunks(source: self, size: size)
    }
}

/// The contents of a ``ZIPByteSource`` as an `AsyncSequence` of chunks.
public struct ZIPSourceChunks: AsyncSequence, Sendable {
    /// Chunks of `Data`.
    public typealias Element = Data
    private let source: any ZIPByteSource
    private let size: Int

    /// Reads `source` from start to end, `size` bytes at a time (at least one).
    public init(source: some ZIPByteSource, size: Int = 64 * 1024) {
        self.source = source
        self.size = Swift.max(1, size)
    }

    /// Starts at the beginning of the source.
    public func makeAsyncIterator() -> Iterator {
        Iterator(source: source, size: size)
    }

    /// Reads the next chunk on demand.
    public struct Iterator: AsyncIteratorProtocol {
        let source: any ZIPByteSource
        let size: Int
        var offset: UInt64 = 0

        /// The next chunk, or `nil` at the end.
        public mutating func next() async throws -> Data? {
            try Task.checkCancellation()
            let chunk = try await source.read(at: offset, count: size)
            guard !chunk.isEmpty else { return nil }
            offset += UInt64(chunk.count)
            return chunk
        }
    }
}

/// Collects written bytes in memory.
public actor ZIPDataSink: ZIPByteSink {
    /// Everything written so far.
    public private(set) var data = Data()

    /// Creates an empty sink.
    public init() {}

    /// Appends `data`.
    public func write(_ data: Data) async throws {
        self.data.append(data)
    }
}

/// Writes to a file.
public actor ZIPFileSink: ZIPByteSink {
    private let handle: FileHandle

    /// Creates the file at `url`, replacing any file already there.
    public init(url: URL) throws {
        try Data().write(to: url)
        handle = try FileHandle(forWritingTo: url)
    }

    /// Appends `data` to the file.
    public func write(_ data: Data) async throws {
        try handle.write(contentsOf: data)
    }

    /// Flushes and closes the file.
    public func close() throws {
        try handle.close()
    }
}

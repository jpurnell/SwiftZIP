import Foundation

/// Writes a ZIP archive to a sink that cannot seek back: a pipe, a socket, an upload.
///
/// ```swift
/// func archive(_ input: URL, to output: URL) async throws {
///     let sink = try ZIPFileSink(url: output)
///     let writer = ZIPStreamWriter(to: sink)
///     try await writer.beginEntry(ZIPEntryHeader(path: "input.bin"))
///     for try await chunk in try ZIPFileSource(url: input).chunks() {
///         try await writer.write(chunk)
///     }
///     try await writer.endEntry()
///     try await writer.finish()
///     try await sink.close()
/// }
/// ```
///
/// An entry's size and CRC-32 are not known when it begins, so they follow its contents in a
/// data descriptor. Calls must not overlap, and after any thrown error the writer refuses
/// further use, because the archive is incomplete.
public actor ZIPStreamWriter {

    /// When to use the ZIP64 form, which holds sizes past 4 GiB.
    public enum ZIP64Policy: Sendable {
        /// For every entry whose size is not known when it begins.
        case automatic
        /// For every entry.
        case always
        /// Never: an entry or archive that needs it throws.
        case never
    }

    /// How to write.
    public struct Options: Sendable {
        /// When to use ZIP64.
        public var zip64: ZIP64Policy
        /// The most entries the archive may hold; each is remembered until ``finish()``.
        public var maxEntryCount: Int
        /// Called after each chunk and each entry.
        public var progress: (@Sendable (ZIPProgress) -> Void)?

        /// Creates options.
        public init(
            zip64: ZIP64Policy = .automatic,
            maxEntryCount: Int = ZIPLimits.defaultMaxEntryCount,
            progress: (@Sendable (ZIPProgress) -> Void)? = nil
        ) {
            self.zip64 = zip64
            self.maxEntryCount = maxEntryCount
            self.progress = progress
        }
    }

    private struct Entry {
        let path: Data
        let method: CompressionMethod
        let time: (time: UInt16, date: UInt16)
        let extraTime: Data
        let attributes: UInt32
        let offset: UInt64
        let declared: (crc: UInt32, size: UInt64)?
        let descriptor: Bool
        let zip64: Bool
        var crc = RunningCRC()
        var compressed: UInt64 = 0
        var uncompressed: UInt64 = 0
    }

    private let sink: any ZIPByteSink
    private let options: Options
    private var entry: Entry?
    private var engine: DeflateEngine?
    private var central = Data()
    private var count = 0
    private var written: UInt64 = 0
    private var taken: UInt64 = 0
    private var busy = false
    private var broken = false
    private var finished = false

    /// Creates a writer that sends the archive to `sink`.
    public init(to sink: some ZIPByteSink, options: Options = Options()) {
        self.sink = sink
        self.options = options
    }

    /// Starts an entry.
    ///
    /// Only `path`, `method`, `modificationDate` and `unixPermissions` are needed. A
    /// `.stored` entry whose header also gives `crc32` and `uncompressedSize` is written
    /// with them up front and needs no descriptor. Without them, a stored entry can be read
    /// back only by a reader able to search for its end, as this package's can; prefer
    /// `.deflated` when the size is unknown. A path ending in `/` is a directory.
    public func beginEntry(
        _ header: ZIPEntryHeader, level: CompressionLevel = .normal
    ) async throws {
        try enter()
        defer { busy = false }
        guard entry == nil else { try fail("an entry is already open") }
        guard count < options.maxEntryCount else { try fail("more entries than maxEntryCount") }
        let path = Data(header.path.utf8)
        guard !path.isEmpty, path.count <= Int(UInt16.max) else { try fail("unusable path") }

        let method: CompressionMethod = header.isDirectory ? .stored : header.method
        var declared: (crc: UInt32, size: UInt64)?
        if header.isDirectory {
            declared = (0, 0)
        } else if method == .stored, let crc = header.crc32, let size = header.uncompressedSize {
            declared = (crc, size)
        }
        let large = declared.map { $0.size >= UInt64(ZIPFormat.overflow) } ?? false
        let zip64: Bool
        switch options.zip64 {
        case .always: zip64 = true
        case .automatic: zip64 = declared == nil || large
        case .never:
            zip64 = false
            guard !large, written < UInt64(ZIPFormat.overflow) else { try breakFor(.sizeExceedsZip64Policy) }
        }

        var extraTime = Data()
        if let date = header.modificationDate {
            extraTime.appendUInt16(0x5455)
            extraTime.appendUInt16(5)
            extraTime.append(0x01)
            extraTime.appendUInt32(UInt32(bitPattern: DOSTime.unixSeconds(date)))
        }
        let permissions = header.unixPermissions ?? (header.isDirectory ? 0o755 : 0o644)
        let kind: UInt16 = header.isDirectory ? 0o040000 : 0o100000
        let new = Entry(
            path: path, method: method,
            time: DOSTime.encode(header.modificationDate ?? Date()), extraTime: extraTime,
            attributes: UInt32(kind | permissions) << 16, offset: written,
            declared: declared, descriptor: declared == nil, zip64: zip64)
        engine = method == .deflated ? try DeflateEngine(level: level) : nil
        entry = new
        try await send(localHeader(for: new))
    }

    /// Adds the next piece of the open entry's contents.
    public func write(_ chunk: Data) async throws {
        try enter()
        defer { busy = false }
        guard var open = entry else { try fail("no entry is open") }
        let bytes = [UInt8](chunk)
        guard !open.path.hasSuffix(Data("/".utf8)) || bytes.isEmpty else {
            try fail("a directory has no contents")
        }
        open.crc.update(bytes[...])
        open.uncompressed += UInt64(bytes.count)
        let output = try engine?.compress(bytes, finish: false) ?? Data(bytes)
        open.compressed += UInt64(output.count)
        try check(open)
        entry = open
        taken += UInt64(bytes.count)
        try await send(output)
        report()
    }

    /// Closes the open entry.
    public func endEntry() async throws {
        try enter()
        defer { busy = false }
        guard var open = entry else { try fail("no entry is open") }
        let rest = try engine?.compress([], finish: true) ?? Data()
        open.compressed += UInt64(rest.count)
        try check(open)
        if let declared = open.declared,
           declared.crc != open.crc.value || declared.size != open.uncompressed {
            try fail("contents do not match the declared size and CRC-32")
        }
        var trailer = rest
        if open.descriptor {
            trailer.appendUInt32(ZIPFormat.descriptor)
            trailer.appendUInt32(open.crc.value)
            if open.zip64 {
                trailer.appendUInt64(open.compressed)
                trailer.appendUInt64(open.uncompressed)
            } else {
                trailer.appendUInt32(UInt32(truncatingIfNeeded: open.compressed))
                trailer.appendUInt32(UInt32(truncatingIfNeeded: open.uncompressed))
            }
        }
        central.append(centralHeader(for: open))
        count += 1
        entry = nil
        engine = nil
        try await send(trailer)
        report()
    }

    /// Writes the central directory and end records. The archive is complete after this.
    public func finish() async throws {
        try enter()
        defer { busy = false }
        guard entry == nil else { try fail("an entry is still open") }
        let start = written
        let size = UInt64(central.count)
        let limit = UInt64(ZIPFormat.overflow)
        let needed = count > 0xFFFE || start >= limit || size >= limit
        guard !needed || options.zip64 != .never else { try breakFor(.sizeExceedsZip64Policy) }
        let zip64 = needed || options.zip64 == .always

        var out = central
        if zip64 {
            out.appendUInt32(ZIPFormat.zip64End)
            out.appendUInt64(UInt64(ZIPFormat.zip64EndSize - 12))
            out.appendUInt16(45)
            out.appendUInt16(45)
            out.appendUInt32(0)
            out.appendUInt32(0)
            out.appendUInt64(UInt64(count))
            out.appendUInt64(UInt64(count))
            out.appendUInt64(size)
            out.appendUInt64(start)
            out.appendUInt32(ZIPFormat.zip64Locator)
            out.appendUInt32(0)
            out.appendUInt64(start + size)
            out.appendUInt32(1)
        }
        out.appendUInt32(ZIPFormat.end)
        out.appendUInt16(0)
        out.appendUInt16(0)
        out.appendUInt16(zip64 ? 0xFFFF : UInt16(truncatingIfNeeded: count))
        out.appendUInt16(zip64 ? 0xFFFF : UInt16(truncatingIfNeeded: count))
        out.appendUInt32(zip64 ? ZIPFormat.overflow : UInt32(truncatingIfNeeded: size))
        out.appendUInt32(zip64 ? ZIPFormat.overflow : UInt32(truncatingIfNeeded: start))
        out.appendUInt16(0)
        finished = true
        central = Data()
        try await send(out)
        report()
    }

    // MARK: - State

    /// Claims the writer for one call. A call that fails leaves `busy` set only until it
    /// returns, and `broken` set for good.
    private func enter() throws {
        guard !broken else { throw ZIPStreamError.writerState("an earlier call failed") }
        guard !finished else { throw ZIPStreamError.writerState("the archive is finished") }
        guard !busy else {
            broken = true
            throw ZIPStreamError.writerState("calls overlapped")
        }
        // Checked here because a call need not reach the sink: the compressor may hold
        // everything it is given.
        do {
            try Task.checkCancellation()
        } catch {
            broken = true
            throw error
        }
        busy = true
    }

    private func fail(_ reason: String) throws -> Never {
        try breakFor(.writerState(reason))
    }

    private func breakFor(_ error: ZIPStreamError) throws -> Never {
        broken = true
        throw error
    }

    private func check(_ open: Entry) throws {
        let limit = UInt64(ZIPFormat.overflow)
        guard open.zip64 || (open.compressed < limit && open.uncompressed < limit) else {
            try breakFor(.sizeExceedsZip64Policy)
        }
    }

    private func send(_ data: Data) async throws {
        guard !data.isEmpty else { return }
        do {
            try Task.checkCancellation()
            try await sink.write(data)
        } catch {
            broken = true
            throw error
        }
        written += UInt64(data.count)
    }

    private func report() {
        options.progress?(ZIPProgress(
            bytesRead: taken, bytesProduced: written, entriesCompleted: count))
    }

    // MARK: - Headers

    private func flags(_ entry: Entry) -> UInt16 {
        // Bit 11: the path is UTF-8. Bit 3: a data descriptor follows.
        entry.descriptor ? 0x0808 : 0x0800
    }

    private func localHeader(for entry: Entry) -> Data {
        var extra = Data()
        var compressed: UInt32 = 0
        var uncompressed: UInt32 = 0
        let size = entry.declared?.size ?? 0
        if entry.zip64 {
            extra.appendUInt16(0x0001)
            extra.appendUInt16(16)
            extra.appendUInt64(size)
            extra.appendUInt64(size)
            compressed = ZIPFormat.overflow
            uncompressed = ZIPFormat.overflow
        } else if !entry.descriptor {
            compressed = UInt32(truncatingIfNeeded: size)
            uncompressed = compressed
        }
        extra.append(entry.extraTime)

        var header = Data()
        header.appendUInt32(ZIPFormat.localHeader)
        header.appendUInt16(entry.zip64 ? 45 : 20)
        header.appendUInt16(flags(entry))
        header.appendUInt16(entry.method.rawValue)
        header.appendUInt16(entry.time.time)
        header.appendUInt16(entry.time.date)
        header.appendUInt32(entry.declared?.crc ?? 0)
        header.appendUInt32(compressed)
        header.appendUInt32(uncompressed)
        header.appendUInt16(UInt16(truncatingIfNeeded: entry.path.count))
        header.appendUInt16(UInt16(truncatingIfNeeded: extra.count))
        header.append(entry.path)
        header.append(extra)
        return header
    }

    private func centralHeader(for entry: Entry) -> Data {
        var large = Data()
        func field(_ value: UInt64) -> UInt32 {
            guard value >= UInt64(ZIPFormat.overflow) else { return UInt32(truncatingIfNeeded: value) }
            large.appendUInt64(value)
            return ZIPFormat.overflow
        }
        // The order in the ZIP64 extra is fixed: size, compressed size, offset.
        let uncompressed = field(entry.uncompressed)
        let compressed = field(entry.compressed)
        let offset = field(entry.offset)
        var extra = Data()
        if !large.isEmpty {
            extra.appendUInt16(0x0001)
            extra.appendUInt16(UInt16(truncatingIfNeeded: large.count))
            extra.append(large)
        }
        extra.append(entry.extraTime)

        var header = Data()
        header.appendUInt32(ZIPFormat.centralHeader)
        header.appendUInt16(3 << 8 | 45)
        header.appendUInt16(entry.zip64 || !large.isEmpty ? 45 : 20)
        header.appendUInt16(flags(entry))
        header.appendUInt16(entry.method.rawValue)
        header.appendUInt16(entry.time.time)
        header.appendUInt16(entry.time.date)
        header.appendUInt32(entry.crc.value)
        header.appendUInt32(compressed)
        header.appendUInt32(uncompressed)
        header.appendUInt16(UInt16(truncatingIfNeeded: entry.path.count))
        header.appendUInt16(UInt16(truncatingIfNeeded: extra.count))
        header.appendUInt16(0)
        header.appendUInt16(0)
        header.appendUInt16(0)
        header.appendUInt32(entry.attributes)
        header.appendUInt32(offset)
        header.append(entry.path)
        header.append(extra)
        return header
    }
}

private extension Data {
    func hasSuffix(_ suffix: Data) -> Bool {
        count >= suffix.count && self.suffix(suffix.count) == suffix
    }
}

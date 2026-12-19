import Foundation

/// Reads a ZIP archive front to back from a source that cannot seek: a pipe, a socket, a
/// download in progress.
///
/// ```swift
/// func list(_ archive: URL) async throws {
///     let chunks = try ZIPFileSource(url: archive).chunks()
///     for try await event in ZIPStreamReader(chunks) {
///         switch event {
///         case .entryStart(let header): print("reading", header.path)
///         case .data(let piece): print(piece.count, "bytes")
///         case .entryEnd(let trailer): print("checked", trailer.path)
///         case .directory(let summary): print(summary.entries.count, "entries agreed")
///         }
///     }
/// }
/// ```
///
/// ## Trusting what arrives early
///
/// The central directory, which says what an archive holds, comes last. Until then a reader
/// sees only the local headers, and a crafted archive can make those disagree with what an
/// ordinary extractor would find. By default this reader checks every entry against the
/// directory and throws ``ZIPStreamError/directoryMismatch(path:)`` on any difference, so
/// **do nothing irreversible with an entry until `.directory` has arrived.**
///
/// An archive with bytes before its first entry or after its end record is refused.
public struct ZIPStreamReader<Source: AsyncSequence & Sendable>: AsyncSequence, Sendable
where Source.Element == Data {

    /// One thing found in the archive.
    public enum Event: Sendable, Equatable {
        /// An entry begins.
        case entryStart(ZIPEntryHeader)
        /// The next piece of the current entry's contents.
        case data(Data)
        /// The current entry ended and its sizes and CRC-32 were right.
        case entryEnd(ZIPEntryTrailer)
        /// The central directory, after the whole source has been read.
        case directory(ZIPDirectorySummary)
    }

    /// The reader yields events.
    public typealias Element = Event

    private let source: Source
    private let limits: ZIPLimits
    private let acceptUnverifiedLocalHeaders: Bool
    private let progress: (@Sendable (ZIPProgress) -> Void)?

    /// Creates a reader.
    ///
    /// - Parameters:
    ///   - source: The archive bytes, in any chunking.
    ///   - limits: Ceilings on entry count and contents. See ``ZIPLimits``.
    ///   - acceptUnverifiedLocalHeaders: Skip the comparison with the central directory.
    ///   - progress: Called after each event.
    public init(
        _ source: Source, limits: ZIPLimits = .default,
        acceptUnverifiedLocalHeaders: Bool = false,
        progress: (@Sendable (ZIPProgress) -> Void)? = nil
    ) {
        self.source = source
        self.limits = limits
        self.acceptUnverifiedLocalHeaders = acceptUnverifiedLocalHeaders
        self.progress = progress
    }

    /// Starts reading the source.
    public func makeAsyncIterator() -> Iterator {
        Iterator(source: source.makeAsyncIterator(),
                 parser: ZIPSequentialParser(limits: limits, verify: !acceptUnverifiedLocalHeaders),
                 progress: progress)
    }

    /// Pulls chunks from the source only when the next event needs them.
    public struct Iterator: AsyncIteratorProtocol {
        var source: Source.AsyncIterator
        private let parser: ZIPSequentialParser
        private let progress: (@Sendable (ZIPProgress) -> Void)?
        private var ended = false

        init(source: Source.AsyncIterator, parser: ZIPSequentialParser,
             progress: (@Sendable (ZIPProgress) -> Void)?) {
            self.source = source
            self.parser = parser
            self.progress = progress
        }

        /// The next event, or `nil` after `.directory`.
        public mutating func next() async throws -> Event? {
            while !ended {
                try Task.checkCancellation()
                if let found = try parser.step() {
                    progress?(parser.progress)
                    return event(found)
                }
                guard let chunk = try await source.next() else {
                    ended = true
                    let summary = try parser.finish()
                    progress?(parser.progress)
                    return .directory(summary)
                }
                parser.append(chunk)
            }
            return nil
        }

        private func event(_ found: ZIPSequentialParser.Found) -> Event {
            switch found {
            case .start(let header): return .entryStart(header)
            case .data(let data): return .data(data)
            case .end(let trailer): return .entryEnd(trailer)
            }
        }
    }
}

import Foundation

/// A ZIP entry's metadata, without its contents.
///
/// Values a sequential reader cannot know when an entry starts are `nil`.
public struct ZIPEntryHeader: Sendable, Equatable {
    /// The entry's path, exactly as the archive spells it. A trailing `/` marks a directory.
    public let path: String
    /// How the contents are compressed.
    public let method: CompressionMethod
    /// When the entry was last modified.
    public let modificationDate: Date?
    /// Unix permission bits. Only the central directory records them.
    public let unixPermissions: UInt16?
    /// CRC-32 of the contents.
    public let crc32: UInt32?
    /// Size as stored in the archive.
    public let compressedSize: UInt64?
    /// Size of the contents.
    public let uncompressedSize: UInt64?

    /// Where the entry's local header is, for readers that can seek. Not part of equality.
    var localHeaderOffset: UInt64 = 0

    /// Whether the entry is a directory.
    public var isDirectory: Bool { path.hasSuffix("/") }

    /// Describes an entry. A writer needs only the path and the method.
    public init(
        path: String, method: CompressionMethod = .deflated, modificationDate: Date? = nil,
        unixPermissions: UInt16? = nil, crc32: UInt32? = nil, compressedSize: UInt64? = nil,
        uncompressedSize: UInt64? = nil
    ) {
        self.path = path
        self.method = method
        self.modificationDate = modificationDate
        self.unixPermissions = unixPermissions
        self.crc32 = crc32
        self.compressedSize = compressedSize
        self.uncompressedSize = uncompressedSize
    }

    /// Compares everything an archive records.
    public static func == (lhs: ZIPEntryHeader, rhs: ZIPEntryHeader) -> Bool {
        lhs.path == rhs.path && lhs.method == rhs.method
            && lhs.modificationDate == rhs.modificationDate
            && lhs.unixPermissions == rhs.unixPermissions && lhs.crc32 == rhs.crc32
            && lhs.compressedSize == rhs.compressedSize
            && lhs.uncompressedSize == rhs.uncompressedSize
    }
}

/// What is known once an entry's contents have been read and checked.
public struct ZIPEntryTrailer: Sendable, Equatable {
    /// The entry's path.
    public let path: String
    /// CRC-32 of the contents, verified.
    public let crc32: UInt32
    /// Size as stored in the archive.
    public let compressedSize: UInt64
    /// Size of the contents.
    public let uncompressedSize: UInt64
}

/// The central directory, which a sequential reader reaches last.
public struct ZIPDirectorySummary: Sendable, Equatable {
    /// The directory's entries, in its own order, with permissions and dates.
    public let entries: [ZIPEntryHeader]
}

/// How far a streaming read or write has got.
public struct ZIPProgress: Sendable, Equatable {
    /// Bytes taken in: archive bytes when reading, entry contents when writing.
    public let bytesRead: UInt64
    /// Bytes given out: entry contents when reading, archive bytes when writing.
    public let bytesProduced: UInt64
    /// Entries finished.
    public let entriesCompleted: Int
}

/// Failures that only streaming has. Damaged input still throws ``ZIPError``.
public enum ZIPStreamError: Error, Equatable, Sendable {
    /// The central directory disagrees with the entries already read.
    case directoryMismatch(path: String)
    /// A stored entry ends with a data descriptor that has no signature, so its end cannot
    /// be found without seeking.
    case unsignedDescriptorOnStoredEntry
    /// The writer was called out of order, concurrently, or after a failure.
    case writerState(String)
    /// An entry or archive needs ZIP64 and the writer was told not to use it.
    case sizeExceedsZip64Policy
}

import Foundation

/// Controls the effort spent on Deflate compression.
///
/// Higher levels produce smaller output at the cost of slower compression.
/// The reader does not need to know the level — all levels decompress identically.
public enum CompressionLevel: Int, Sendable, Equatable {
    /// Fastest compression (zlib level 1).
    case fastest = 1
    /// Fast compression (zlib level 3).
    case fast = 3
    /// Balanced compression (zlib level 5, matches Apple Compression framework).
    case normal = 5
    /// Best compression ratio (zlib level 9).
    case best = 9
}

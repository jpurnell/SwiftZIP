# SwiftZIP

Pure-Swift ZIP archive reader and writer, and a gzip reader and writer. No vendored C code —
uses system zlib for compression level control and Apple's Compression framework as
the default.

## Features

- Read and write ZIP archives with stored and deflated entries
- Compression levels (fastest/fast/normal/best) via zlib, with Compression framework default
- Directory entries with Unix file permissions (644/755 defaults)
- Extended timestamps (UT extra field, 1-second precision) with DOS fallback
- ZIP64 extensions for archives exceeding 65,535 entries or 4GB sizes
- CRC-32 integrity verification on read
- Reads gzip files (RFC 1952), including several members back to back, a separate container over the same
  DEFLATE stream, with the trailing CRC-32 verified
- Writes gzip members (RFC 1952) with `GzipMember.compress`: deterministic bytes, any
  level, readable by `gunzip` and by `GzipMember.decompress`
- Reads zlib-wrapped streams (RFC 1950) of unknown output size, with Adler-32 verified
- Unicode path support (accented, CJK, emoji characters)
- Safe on untrusted input: declared sizes are checked before allocation, and configurable
  limits stop decompression bombs (see [Reading untrusted input](#reading-untrusted-input))
- Swift 6 strict concurrency compliance (all types Sendable)

## Streaming

For data that is too large to hold, or arrives from a pipe or socket. Memory stays flat
whatever the size.

```swift
import Foundation
import SwiftZIP

// Gzip, either direction. Any AsyncSequence of Data works; this one reads a file in pieces.
func recompress(_ input: ZIPSourceChunks, to sink: some ZIPByteSink) async throws {
    let plain = GzipStream.decompress(input, limit: 4 << 30)
    for try await piece in GzipStream.compress(plain) { try await sink.write(piece) }
}

// ZIP from a source that cannot seek
func list(_ input: ZIPSourceChunks) async throws {
    for try await event in ZIPStreamReader(input) { print(event) }
}

// ZIP from a file, one entry at a time
func extractFirst(of url: URL, to sink: some ZIPByteSink) async throws {
    let archive = try await ZIPArchive(source: ZIPFileSource(url: url))
    guard let entry = archive.entries.first else { return }
    for try await piece in archive.body(of: entry) { try await sink.write(piece) }
}

// ZIP to a sink that cannot seek back
func writeLog(_ chunk: Data, to sink: some ZIPByteSink) async throws {
    let writer = ZIPStreamWriter(to: sink)
    try await writer.beginEntry(ZIPEntryHeader(path: "log.txt"))
    try await writer.write(chunk)
    try await writer.endEntry()
    try await writer.finish()
}
```

A forward-only ZIP reader learns what the archive claims to hold only at its end. It checks
every entry against that central directory and throws on a mismatch, so do nothing
irreversible until the `.directory` event arrives. Contents from any streaming reader are
checked at the end of each entry or member, after they have been delivered.

## Requirements

- Swift 6.2+ (swift-tools-version 6.2)
- macOS 14+ / iOS 17+ / watchOS 10+ / visionOS 1+, and Linux (Swift 6.2+). Linux uses zlib
  for every compression and decompression (the Apple Compression framework is not used
  there) and needs zlib's headers: `apt install zlib1g-dev` (Debian/Ubuntu) or
  `yum install zlib-devel`. `scripts/linux-check.sh` builds and tests on a Linux host.

## Installation

Add SwiftZIP to your `Package.swift`, as a package dependency and as a dependency of your
target:

```swift
// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "YourPackage",
    platforms: [.macOS(.v14)],
    dependencies: [
        .package(url: "https://github.com/jpurnell/SwiftZIP.git", from: "1.1.0"),
    ],
    targets: [
        .target(name: "YourTarget", dependencies: ["SwiftZIP"]),
    ]
)
```

## Usage

### Writing a ZIP archive

```swift
import SwiftZIP

func writeArchive(to fileURL: URL) throws -> Data {
    let entries = [
        ZIPEntry(path: "hello.txt", data: Data("Hello, World!".utf8)),
        ZIPEntry(path: "data.xml", data: Data("<root/>".utf8), method: .deflated, compressionLevel: .best),
        ZIPEntry(path: "script.sh", data: Data("#!/bin/sh".utf8), unixPermissions: 0o755),
        ZIPEntry.directory("src/"),
    ]

    // Write to file
    try ZIPWriter.write(entries: entries, to: fileURL)

    // Write to Data
    return try ZIPWriter.write(entries: entries)
}
```

### Reading a ZIP archive

```swift
func readArchive(_ archiveData: Data) throws {
    // Read all entries
    for entry in try ZIPReader.read(from: archiveData) {
        print("\(entry.path): \(entry.data.count) bytes")
    }

    // Read a single entry by path
    if let entry = try ZIPReader.readEntry(named: "hello.txt", from: archiveData) {
        print(String(decoding: entry.data, as: UTF8.self))
    }

    // List entry paths without extracting
    print(try ZIPReader.listEntries(in: archiveData))
}
```

### Reading a gzip file

```swift
func readGzip(file url: URL, data gzData: Data) throws -> (Data, Data) {
    // Accepts .gz and plain files alike, so a caller that may receive either need not branch
    let bytes = try GzipMember.read(contentsOf: url)

    // Or decompress in memory, with each member's CRC-32 and size checked
    let out = try GzipMember.decompress(gzData)
    return (bytes, out)
}
```

A file of several members, such as `cat a.gz b.gz > both.gz`, reads as their contents joined.
`limit` covers all of them together, and bytes after the last member that are not another
member are an error.

### Writing a gzip member

```swift
func compressResponse(_ jsonData: Data) throws -> (body: Data, smallest: Data) {
    // One RFC 1952 member, for a `Content-Encoding: gzip` response body or a .gz file
    let body = try GzipMember.compress(jsonData)                 // .normal
    let smallest = try GzipMember.compress(jsonData, level: .best)
    return (body, smallest)
}
```

The header carries no name and no time (`MTIME` 0, `OS` 255), so the same input and level
give the same bytes. `compress` always uses zlib, never the Apple Compression framework, so
it runs the same code on every platform. Memory is the input (never copied) plus one output
buffer trimmed to the result, about 2x the input at worst and 1.3x for repetitive JSON. A
member made from more than 4 GiB carries its length modulo 2^32, as RFC 1952 defines.
Repetitive JSON compresses 8x to 10x; 10 MiB takes about 0.07 s at `.normal` on an M-series Mac.

### Reading untrusted input

Every read path treats its input as hostile. The guarantee:

- **An untrusted archive, gzip member, or zlib stream cannot trap the process.** Every
  size, count, and offset read from the input is converted with `Int(exactly:)`, and every
  offset-plus-length is overflow-checked. Anything that does not fit throws a `ZIPError`.
- **It cannot make the reader allocate beyond the limits.** Declared sizes are checked
  *before* any buffer is allocated — against what the format makes possible (a stored
  entry's two sizes must agree; DEFLATE cannot expand past 1032:1) and against `ZIPLimits`.
  A zlib stream declares no size, so its output is cut off one byte past the limit.

| Limit | Default | Error when crossed |
|---|---|---|
| `maxEntryUncompressedSize` | 1 GiB | `.limitExceeded(.entryUncompressedSize, value:maximum:)` |
| `maxTotalUncompressedSize` | 4 GiB | `.limitExceeded(.totalUncompressedSize, value:maximum:)` |
| `maxEntryCount` | 65,536 | `.limitExceeded(.entryCount, value:maximum:)` |

The defaults are far above any document, spreadsheet, or firmware package, and far below
what a decompression bomb would demand. Callers with smaller payloads should say so:

```swift
func readUntrusted(_ downloadedData: Data, gzip gzData: Data, zlib zlibData: Data) throws {
    let limits = ZIPLimits(maxEntryUncompressedSize: 16 << 20,   // 16 MiB
                           maxTotalUncompressedSize: 64 << 20,
                           maxEntryCount: 64)
    let entries = try ZIPReader.read(from: downloadedData, limits: limits)

    let gz = try GzipMember.decompress(gzData, limit: 16 << 20)
    let raw = try ZlibStream.inflate(zlibData, limit: 16 << 20)
    print(entries.count, gz.count, raw.count)
}
```

Every existing call compiles unchanged and gets `ZIPLimits.default`.

Limits bound memory and CPU, not paths: `ZIPEntry.path` is returned exactly as the
archive spells it, so a caller writing entries to disk must still reject absolute paths
and `..` components itself.

## Limitations

- No encryption support
- No multi-disk archive support
- `ZIPReader`, `ZIPWriter`, `GzipMember` and `ZlibStream` work in memory; zlib streams have no
  streaming form
- The streaming ZIP readers refuse encrypted entries; the forward-only one also refuses
  archives with bytes before the first entry, and stored entries whose data descriptor has
  no signature

## Versioning

SwiftZIP follows semantic versioning from 1.0.0. `ZIPError` may gain cases in a later minor
release, so include `@unknown default` when you `switch` over it.

## License

Apache License 2.0 — see [LICENSE](LICENSE) and [NOTICE](NOTICE).

Permissive deliberately. This is shared plumbing: it is more useful the more
widely it is used, and it carries no copyleft. The copyleft layers of the family
(SwiftExcelFunctions, BusinessMath, BusinessMathExcel) are AGPLv3 with a
commercial option; copyleft may depend on permissive, never the reverse.

# ``SwiftZIP``

Read and write ZIP archives, and read and write gzip members, in pure Swift.

## Overview

SwiftZIP implements the two container formats built on DEFLATE, with no dependency
beyond zlib for the compression itself:

- **ZIP** — the archive format, via ``ZIPReader`` and ``ZIPWriter``. Both understand
  ZIP64, so archives above 4 GiB or 65,535 entries round-trip correctly.
- **gzip** — the stream compression format, via ``GzipMember``. A gzip file is not a ZIP
  file; it is one DEFLATE stream between an RFC 1952 header and trailer. Write one with
  ``GzipMember/compress(_:level:)``.

Every read path is total: malformed, truncated, or hostile input throws a
``ZIPError`` and never traps. One vocabulary covers all three containers — which one
failed is told by the call you made, not by the error.

### Reading an archive

```swift
import Foundation
import SwiftZIP

// A real archive to read back: an empty `Data()` is a truncated archive, not an
// empty one, and reading it throws.
let archiveData = try ZIPWriter.write(entries: [
    ZIPEntry(path: "notes.txt", data: Data("hello".utf8))
])
for entry in try ZIPReader.read(from: archiveData) where !entry.isDirectory {
    print(entry.path, entry.data.count)
}
```

Entries decompress as they are read, so ``ZIPEntry/data`` is the plain bytes.
Writing is the mirror image:

```swift
import Foundation
import SwiftZIP

let entries = [ZIPEntry(path: "notes.txt", data: Data("hello".utf8))]
let archive = try ZIPWriter.write(entries: entries)
```

### Writing a gzip member

``GzipMember/compress(_:level:)`` makes one deterministic RFC 1952 member, suitable for a
`Content-Encoding: gzip` response body:

```swift
import Foundation
import SwiftZIP

let json = Data(#"{"findings":[]}"#.utf8)
let body = try GzipMember.compress(json, level: .best)
print(try GzipMember.decompress(body) == json)
```

### Reading untrusted input

An archive declares its own sizes, and a hostile one lies about them. Every size,
count, and offset it declares is converted without trapping, and every declared size
is checked before anything is allocated: against what the format makes possible, and
against ``ZIPLimits`` — by default 1 GiB per entry, 4 GiB in total, and 65,536 entries.
A caller that knows its payloads are small should say so:

```swift
import Foundation
import SwiftZIP

let downloaded = try ZIPWriter.write(entries: [
    ZIPEntry(path: "firmware.bin", data: Data(repeating: 0xA5, count: 256))
])
let limits = ZIPLimits(maxEntryUncompressedSize: 16 << 20,
                       maxTotalUncompressedSize: 64 << 20,
                       maxEntryCount: 64)
do {
    let entries = try ZIPReader.read(from: downloaded, limits: limits)
    print(entries.map(\.path))
} catch ZIPError.limitExceeded(let limit, let value, let maximum) {
    print("refused: \(limit.rawValue) \(value) > \(maximum)")
}
```

``GzipMember`` and ``ZlibStream`` take the same ceiling as a `limit:` argument.

``ZIPReader``, ``GzipMember`` and ``ZlibStream`` read their whole input into memory and
return their whole output; see Streaming for data that should not be held.

A later minor release may add a ``ZIPError`` case. Include `@unknown default` when you
`switch` over it.

### Reading a gzip file

``GzipMember/read(contentsOf:limit:)`` accepts both compressed and plain files, so a
caller that may receive either does not have to branch:

```swift
import Foundation
import SwiftZIP

let url = URL(fileURLWithPath: NSTemporaryDirectory())
    .appendingPathComponent("index.jsonl")
try Data("{\"ok\":true}\n".utf8).write(to: url)

let bytes = try GzipMember.read(contentsOf: url)   // .gz or not
```

Correctness is checked, not assumed: each member's CRC-32 and size are verified against the
decompressed bytes, so silent corruption is reported rather than returned.

A gzip file may hold several members back to back, as `cat a.gz b.gz` produces. All of them
are read and joined, `limit` covers their total, and anything after the last member that is
not another member is an error.

### Streaming

Each of these holds one chunk at a time, whatever the size of the data.

```swift
import Foundation
import SwiftZIP

func streamingRoundTrip(folder: URL) async throws {
    let url = folder.appendingPathComponent("out.zip")
    let sink = try ZIPFileSink(url: url)
    let writer = ZIPStreamWriter(to: sink)
    try await writer.beginEntry(ZIPEntryHeader(path: "log.txt"))
    try await writer.write(Data("one line\n".utf8))
    try await writer.endEntry()
    try await writer.finish()
    try await sink.close()

    let archive = try await ZIPArchive(source: ZIPFileSource(url: url))
    for entry in archive.entries {
        for try await piece in archive.body(of: entry) {
            print(entry.path, piece.count)
        }
    }

    let chunks = try ZIPFileSource(url: url).chunks()
    for try await piece in GzipStream.compress(chunks) {
        print("compressed", piece.count)
    }
}
```

``ZIPStreamReader`` reads from a source that cannot seek. The central directory comes last,
so it checks each entry against it at the end: do nothing irreversible with what it delivers
until the `.directory` event arrives.

## Topics

### Reading and writing archives

- ``ZIPReader``
- ``ZIPWriter``
- ``ZIPEntry``

### Streaming

- ``ZIPStreamReader``
- ``ZIPStreamWriter``
- ``ZIPArchive``
- ``GzipStream``
- ``ZIPByteSource``
- ``ZIPByteSink``
- ``ZIPStreamError``

### Reading gzip and zlib

- ``GzipMember``
- ``ZlibStream``

### Untrusted input

- ``ZIPLimits``

### Compression settings

- ``CompressionLevel``
- ``CompressionMethod``

### Errors

- ``ZIPError``

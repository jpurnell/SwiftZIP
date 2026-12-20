# Design Proposal: streaming read and write, non-seekable sources, and progress (SwiftZIP 1.1)

**Status:** Implemented in 1.1.0; section 12 records where the build differs. Written 2026-12-18 after a design spike (section 2).
**Parent:** `0003-MultiMemberGzip.md` (1.0 scope; section 4.4 argues streaming is additive), `project/master_plan.md` "The road to 1.0".
**Owner direction (2026-12-18):** streaming must cover **read and write**, and **non-seekable** sources and sinks are in scope. Progress rides on it.
**Everything marked verified was run in the spike.** Everything marked UNVERIFIED was not.

## 1. Verdict

Streaming read, streaming write, non-seekable input and progress are all **additive**. Nothing in the 1.0 surface has to change: `ZIPEntry` stays as it is (it holds `data: Data`, so a streaming path needs its own header type, `ZIPEntryHeader`), `ZIPLimits` gains defaulted fields, and no `ZIPError` case is added (section 6). The residual 2.0 risk named in 0003 section 4.4 does not materialise. So **1.0 can ship first as 0003's Option A, and streaming is 1.1.** The one thing that must happen *before* the 1.0 tag is the small set of decisions in section 9, because they cost nothing now and a major version later.

Lift: see section 10. The 2 to 3 weeks in 0003 was a reader-only estimate made without a prototype; the spike lowers it, but I have not built the production version.

## 2. The spike (verified)

A throwaway prototype (kept unbuilt in `project/spikes/`) with three tests. All pass on macOS (arm64, Swift 6.4.3). Linux was **not** run.

| What | Result |
|---|---|
| Sequential reader (no seek, no central directory until the end) over `zip -r - .` piped to a non-seekable stdout, fed at 1, 7, 4096 and 1,048,576 bytes per chunk | Passes: every file byte-identical; the central directory at the end is counted; reader buffer peak under 200 KB at the small chunk sizes |
| Same reader over Python `zipfile` writing to a pipe with `force_zip64=True` (bit 3 and 8-byte descriptors) | Passes |
| Streaming writer (deflate state kept across 10,007-byte writes, bit 3, zip64 local extra with unknown sizes, 8-byte descriptors, no seek-back) | Archive accepted by `unzip -t`, Python `zipfile.testzip()`, `bsdtar -tf`, the existing eager `ZIPReader.read`, and the new sequential reader |

Two findings that change the design:

1. **Real Info-ZIP pipe output contains stored entries with a data descriptor** (`random.bin`, which does not compress). The end of a stored entry is not declared anywhere, so a sequential reader cannot know where it stops. The first prototype threw on it. The fix that passes: scan for the descriptor signature `PK\x07\x08` and accept a candidate only when its CRC equals the CRC of the bytes read so far **and** its compressed size equals the byte count, holding back the last 23 bytes until a decision. A **descriptor with no signature cannot be found this way** (the signature is optional in the spec); that case is a named refusal.
2. **My own first writer produced the same shape** (stored, bit 3), which a naive sequential reader cannot read. So the writer's unsized-stored behaviour has to be a deliberate decision (section 5).

Small bug found and fixed in the prototype, worth a test in the real code: the central-directory tail is shorter than a central record (22-byte end record), so a reader that waits for 46 bytes before checking the signature never finishes.

## 3. Shapes

All new, all beside the frozen eager API. Names are reserved by this proposal; a grep for collisions with the 1.0 surface is a step in section 10.

```swift
// Bytes in and out
public protocol ZIPByteSource: Sendable { var length: UInt64 { get }; func read(at offset: UInt64, count: Int) async throws -> Data }   // seekable
public protocol ZIPByteSink: Sendable   { func write(_ data: Data) async throws }                                                          // no seek-back

// Metadata that does not carry the body
public struct ZIPEntryHeader: Sendable, Equatable { path, method, modificationDate?, unixPermissions?, crc32?, compressedSize?, uncompressedSize?, isDirectory }

// Reading, sequential (works on any AsyncSequence<Data>, including a socket or a pipe)
public struct ZIPStreamReader<Source: AsyncSequence & Sendable>: AsyncSequence where Source.Element == Data {
    public enum Event: Sendable { case entryStart(ZIPEntryHeader); case data(Data); case entryEnd(ZIPEntryTrailer); case directory(ZIPDirectorySummary) }
    public init(_ source: Source, limits: ZIPLimits = .default)
}

// Reading, seekable (random access: list without loading, extract one entry, body as chunks)
public struct ZIPArchive: Sendable {
    public init(source: some ZIPByteSource, limits: ZIPLimits = .default) async throws
    public var entries: [ZIPEntryHeader] { get }
    public func body(of entry: ZIPEntryHeader) -> some AsyncSequence<Data, Error>
}

// Writing
public actor ZIPStreamWriter {
    public init(to sink: some ZIPByteSink, options: ZIPStreamWriterOptions = .init())
    public func beginEntry(_ header: ZIPEntryHeader, method: CompressionMethod = .deflated, size: ZIPKnownSize? = nil) async throws
    public func write(_ chunk: Data) async throws
    public func endEntry() async throws
    public func finish() async throws   // central directory and end records
}
```

Decisions inside those shapes:

- **Pull, not push.** The reader is a custom `AsyncSequence` with no internal buffer. `AsyncThrowingStream` buffers without bound by default, which would defeat the memory cap. Memory is bounded by one chunk plus one header (at most 30 + 65,535 + 65,535 bytes), and by `maxEntryCount` for the trailing central directory.
- **A flat event stream, not a nested sequence per entry.** In a forward-only source an entry's body must be consumed before the next header is reachable; a nested per-entry sequence makes that a runtime trap. Flat events make it impossible to get wrong. The seekable `ZIPArchive.body(of:)` has no such hazard and can be nested.
- **zlib on every platform for streaming.** The eager path uses the Compression framework on Apple and zlib elsewhere. Streaming needs a persistent `z_stream` per entry; using zlib everywhere gives one code path and one Linux result. UNVERIFIED: its speed against the framework on Apple (measure on the 313 MB member, as 0003 phase 3 does).
- **Cancellation:** every `await` honours `Task` cancellation; the writer is left unusable after a throw and says so.

### Gzip (owner, 2026-12-18): read and write

All non-streaming gzip, multi-member reading and writing, ships in **1.0** (writer design: `0005-GzipWriter.md`). Streaming is **1.1**, including streaming gzip read and write. The streaming gzip API is not designed yet, and section 10 does not include its estimate.

## 4. Reading without a seek: what is lost, and what the design does about it

A sequential reader has no central directory until the very end. Consequences, all real:

| Lost at entry start | Consequence | Design |
|---|---|---|
| `unixPermissions` and external attributes (central directory only) | Header has `nil`; they arrive in `.directory` at the end | Documented; `ZIPEntryTrailer` and `.directory` carry them; a caller that needs them before writing a file must buffer or use the seekable path |
| Sizes (when bit 3 is set) | `compressedSize` and `uncompressedSize` are `nil` in the header | Enforce the limits on **running counts**; for deflate check expansion against bytes consumed (`Deflate.maxExpansionRatio`) as it goes |
| Which entries the archive *means* (the directory is authoritative; an archive can hold stale or appended entries, prefix bytes, or be two archives concatenated) | A sequential reader sees what the local headers say, which can differ from what an extractor using the directory sees: the classic parser-differential attack | **The directory is read at the end and cross-checked against every entry the reader emitted (name, CRC, sizes, order, count); a mismatch throws.** This is on by default and is the main security property of the mode. `.entryEnd` is "verified so far", not "final"; the doc says a caller must not act irreversibly until `.directory` has arrived. A caller who cannot wait can opt out of the cross-check and the option is named `acceptUnverifiedLocalHeaders` |
| Stored plus bit 3 | End unknown | The signed-descriptor scan with CRC and size match (finding 1); a descriptor with no signature is refused with a new streaming error |
| Archive with leading bytes (self-extracting, polyglot) | A sequential reader sees no signature | Refused. The seekable path (`ZIPArchive`) tolerates them as the eager reader does today |

## 5. Writing without a seek-back

When the size and CRC are unknown at `beginEntry`, the local header cannot hold them, so the entry uses a **data descriptor** (bit 3). Choices, each with a default:

- **zip64 when the size is unknown.** The spike writes a zero zip64 extra in the local header and 8-byte descriptor fields, which is what Python does with `force_zip64`. Cost: 20 bytes per entry and "version needed 45". Option `zip64: .automatic (default) | .always | .never`; `.never` throws if an entry passes 4 GiB, as Python does.
- **Known size and CRC up front** (`ZIPKnownSize`): no descriptor, no zip64 unless over 4 GiB, and the archive is readable by the simplest tools. This is also the fast path for writing a file already on disk.
- **Incompressible data.** The eager writer falls back to stored when deflate does not shrink the data. A streaming writer cannot go back, so a deflated entry may expand by about 0.03% plus a few bytes; the doc says so. A caller who knows the data is incompressible passes `.stored`, which with an unknown size writes a stored-plus-bit-3 entry that this package's reader can read (finding 1) but a reader that cannot scan will refuse. The doc says so, and the default for unknown-size entries is deflate.
- **Central directory** is held in memory until `finish()` (about 46 bytes plus the name per entry); bounded by `maxEntryCount`.
- **Order and state errors** (`write` before `beginEntry`, `finish` twice) are thrown, not `precondition`, so a library user cannot crash a service.

## 6. Errors

Format problems reuse the existing `ZIPError` cases (`truncated`, `invalidSignature`, `malformedHeader`, `checksumMismatch`, `decompressionFailed`, `limitExceeded`). New situations go in a **new enum, `ZIPStreamError`**, not as new `ZIPError` cases, because a new case breaks callers' exhaustive `switch` (the 0.8.0 CHANGELOG records exactly that happening once; SwiftMediaMerge's `FFmpegError` follows the same rule). Cases: `directoryMismatch(path:)`, `unsignedDescriptorOnStoredEntry`, `sourceFailed(String)`, `sinkFailed(String)`, `writerState(String)`, `sizeExceedsZip64Policy`. Cancellation is Swift's `CancellationError`, not ours.

## 7. Progress

Reader: every `Event` carries a running `ZIPProgress { bytesRead, bytesProduced, entriesCompleted, totalBytes: UInt64? }`; `totalBytes` is known only for the seekable path (from the directory) and is `nil` for a pure stream, where a fraction cannot be computed honestly. Writer: an optional `@Sendable (ZIPProgress) -> Void` on `ZIPStreamWriterOptions`, called after each chunk and each entry. Progress goes **only** on the new entry points; the eager functions are unchanged (0003 section 4.4).

## 8. Tests (written first, red then green)

1. The spike's three cases, rebuilt as fixtures committed under `Tests/SwiftZIPTests/Fixtures/streaming/` (generated by `zip -`, Python `force_zip64`, and the writer itself), so the tests do not shell out at run time on Linux.
2. Every chunk size from 1 to 70,000 on a small archive, and a fixed sample on a large one. Truncation at **every byte offset** of a small archive: the reader throws `truncated` and never hangs or traps.
3. Hostile: expansion bomb with no declared size, a lying descriptor (CRC right, size wrong, and the reverse), a fake descriptor inside stored data that matches the running CRC (the cross-check must catch the smuggling), local header and central directory disagreeing, duplicate names, a central directory claiming more entries than `maxEntryCount`, a header with a 65,535-byte name and extra.
4. Writer: read back with `unzip -t`, Python, `bsdtar` and the eager reader (CI can shell out where those exist; the committed archives cover where they do not); unknown-size, known-size, zip64 `.always`, `.never` over 4 GiB (a sparse or synthetic sink, not real data), directory entries, empty entries, incompressible data.
5. Cancellation mid-entry, source throwing mid-entry, sink throwing mid-entry.
6. Memory: a 1 GiB entry streamed through a counting sink with a peak-resident assertion; a sink that is slow must slow the reader (back-pressure).
7. Linux on a Linux host, from the start, not at the end.

## 9. Decisions to take before the 1.0 tag (cheap now, expensive later)

1. 1.0 does not add `ZIPError` cases; streaming errors live in `ZIPStreamError`.
2. `ZIPLimits` stays non-`@frozen` with a defaulted memberwise `init`; the streaming chunk size is a new defaulted field, added in 1.1.
3. The 1.0 DocC says the eager functions read the whole input and tells callers to include `@unknown default` when switching on `ZIPError`.
4. The reserved names in section 3 are unused in the 1.0 surface (grep step).
5. `ZIPEntry` is **not** extended. A streaming entry is a `ZIPEntryHeader` plus chunks.

## 10. Lift (UNVALIDATED agent estimates; the spike removed the biggest unknowns)

| Work | Days |
|---|---|
| Reader: incremental inflater, header and descriptor parsing, the directory cross-check, limits on running counts, pull-based `AsyncSequence` | 1 to 1.5 |
| Seekable `ZIPArchive` over `ZIPByteSource` (EOCD scan from the tail through a source, zip64, lazy bodies), plus file and `Data` sources | 1 |
| Writer: actor, deflate state, descriptors, zip64 policy, known-size path | 1 |
| Progress, options, errors, cancellation | 0.5 |
| Hostile and boundary tests, fixtures, memory test | 1 to 1.5 |
| Linux run and fixes, performance measurement against the Compression framework | 0.5 to 1 |
| Docs: DocC articles (streaming, non-seekable trade-offs, security), README, CHANGELOG, master plan | 0.5 to 1 |
| **Total** | **about 5.5 to 7.5 days, for read and write and non-seekable** |

It is **not** achievable by 2026-12-21 alongside 0003's 1.0 work. Sequence: 0003 (1.0, about 1.5 days) first, because multi-member gzip needs the same `Deflate.inflateRaw` and it is a behaviour change that must precede the 1.0 freeze; then this as 1.1.

## 11. Open questions for the owner

| # | Question | Default |
|---|---|---|
| 1 | Streaming ships as **1.1**, after a 1.0 on the 0003 scope? Or does 1.0 wait for it? | 1.1; the spike shows it is additive |
| 2 | Directory cross-check on by default for the sequential reader? | Yes |
| 3 | Unknown-size entries written zip64 by default (+20 bytes per entry)? | Yes, `.automatic` |
| 4 | Add streaming for **gzip** too (`GzipMember` is eager and multi-member work already builds the incremental inflater)? | Yes, same release, small |
| 5 | Streaming **write of the central directory in a non-seekable sink** needs the whole directory in memory: acceptable? | Yes, bounded by `maxEntryCount` |
| 6 | Platforms: the package declares macOS, iOS, watchOS and visionOS; `AsyncSequence` and actors are available on all. Linux becomes verified in 0003. | As declared |

## 12. As built (1.1.0)

- **Gzip** streaming is `GzipStream.decompress` and `GzipStream.compress`, both over any
  `AsyncSequence` of `Data`.
- **Progress** is a callback on the reader and writer, not a field on every event.
- **The directory cross-check** matches records to entries by local header offset, so a
  directory sorted differently from the file passes; every entry must appear exactly once.
  It also checks the end record's entry count and directory offset.
- **No separate expansion check** for entries of undeclared size: DEFLATE cannot exceed
  1032:1, and the running counts are held to the limits.
- **`ZIPStreamError`** has no source or sink cases: their errors are passed through unchanged.
- **`ZIPKnownSize`** is not a type. A stored entry whose header gives `crc32` and
  `uncompressedSize` is written without a descriptor.
- **`ZIPLimits`** gained no field; passes are a fixed 256 KiB.
- An unsigned descriptor on a stored entry is reported when the input ends like a whole
  archive with no comment; otherwise as `truncated`.
- Measured on an arm64 Mac: writing a 1 GiB ZIP entry and round-tripping 1 GiB of gzip
  peaked at 13 MB resident. Output accepted by `unzip -t`, Python `zipfile`, `bsdtar`, `gzip`.

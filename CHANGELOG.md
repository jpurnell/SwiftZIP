# Changelog

All notable changes to SwiftZIP will be documented in this file.

## [Unreleased]

## [1.1.1] - 2026-12-20

Fixes to streaming. Upgrade if you read files through `ZIPFileSource`.

### Fixed

- `ZIPFileSource` no longer keeps everything it has read in memory on Apple platforms.
  Reading a 512 MiB entry through it grew the process by about 510 MiB; `chunks()` and
  `ZIPArchive` over a file were both affected.
- `ZIPStreamWriter` calls now throw `CancellationError` in a cancelled task even when the
  compressor has nothing to send yet. `write` could previously succeed.
- `GzipStream.decompress` no longer delivers further pieces from buffered input after its
  task is cancelled.

### Tests

- Streaming: cancellation, failing sources and sinks, the ZIP64 `.never` limits, lying data
  descriptors, duplicate and maximum-length names, every chunk size for a small archive,
  back-pressure from the consumer to the source, and a 32 MiB ceiling on memory growth
  over 512 MiB streams, each measured in its own process.

### Documentation

- Every Swift example in the README now compiles, and the quality gate checks them
  (`doc-code.includeReadme`). Before this it compiled only the DocC catalogue.

## [1.1.0] - 2026-12-19

Streaming, for ZIP and gzip, reading and writing. Additive: no existing signature changes.

### Added
- `GzipStream.decompress(_:limit:)` and `GzipStream.compress(_:level:)` over any
  `AsyncSequence` of `Data`
- `ZIPStreamReader`: reads from a source that cannot seek, and checks every entry against
  the central directory
- `ZIPStreamWriter`: writes to a sink that cannot seek back, with data descriptors and a
  ZIP64 policy
- `ZIPArchive`: lists an archive from a seekable source and reads one entry at a time
- `ZIPByteSource` and `ZIPByteSink`, with `Data` and file forms; `ZIPEntryHeader`,
  `ZIPProgress`, `ZIPStreamError`
- Progress callbacks on the streaming ZIP reader and writer

### Fixed
- `ZIPWriter` trapped on a modification date past January 2038 or past 2107. Such dates are
  now held at the last value the field can carry

## [1.0.0] - 2026-12-19

The first stable release: all non-streaming ZIP and gzip, on Apple platforms and Linux.

The project's plan said 1.0 would ship only when its whole roadmap was complete. It ships
**without** a streaming reader, progress reporting or password support. The bar had treated
"complete" as if it meant "stable"; each of those three can be added without breaking
anything, and the one change that did alter behaviour (multi-member gzip) is in.

### Changed
- `GzipMember.decompress` and `read(contentsOf:)` read **every** member of a gzip file and
  return their contents joined (RFC 1952 section 2.2). A concatenated file used to throw.
  `limit` covers all members together. No signature or `ZIPError` case changed
- A member over `limit` is now detected while inflating, so `.limitExceeded` reports
  `limit + 1` as its value rather than the declared ISIZE. A lying ISIZE is
  `.malformedHeader`, and bytes after the last member that are not a member are
  `.invalidSignature`
- Gzip is inflated with zlib on every platform. On a 313 MB (296 MB decompressed) member on
  an arm64 Mac, release build: 1.34 s and 476 MB peak, against 1.61 s and 856 MB in 0.9.0

### Added
- A Linux CI workflow that builds and tests with the Swift 6.4 image

## [0.9.0] - 2026-12-18

Gzip can be written as well as read. Additive: no existing signature changes.

### Added
- `GzipMember.compress(_:level:)`: one RFC 1952 member from `Data`. Header is
  `1f 8b 08 00 00000000 XFL FF` (no name, `MTIME` 0, `OS` 255; `XFL` 2 for `.best`, 4 for
  `.fastest`, else 0), then raw DEFLATE, then CRC-32 and ISIZE little-endian. The same input
  and level give the same bytes. It always uses zlib (never the Compression framework), so it
  is the same code on every platform. Input is not copied; the output is one `malloc`'d buffer
  of zlib's bound, trimmed to the result. Inputs over 4 GiB are fed to zlib in 1 GiB spans and
  carry ISIZE modulo 2^32, as RFC 1952 defines
- `GzipWriterTests`, with fixtures written by the new writer and verified with the system
  `gunzip -c` and `gzip -t`

### Fixed
- `GzipMember.decompress` could not read an empty member (declared size 0): it asked the
  decoder for a 1-byte buffer and treated 0 bytes produced as a failure. Found by the
  writer's empty-input round trip. An empty member now reads as empty `Data`

### Notes
- Measured on an arm64 Mac, 10 MiB of repetitive JSON: 8.7x at `.normal` (1.2 MB), 7.0x at
  `.fastest`, 9.6x at `.best`; about 0.07 s at `.normal`, 0.03 s at `.fastest`, 0.2 s at
  `.best` (release). Peak memory above the input: about 3 MB for that JSON, about 11 MB for
  10 MiB of incompressible data
- Linux: all 184 tests pass on x86_64 (native, Swift 6.4.3) and aarch64 (Debian 13,
  cross-compiled with the `6.4.2-RELEASE_debian_trixie_aarch64` SDK and run on the target).
  `Package.swift` now names zlib's `pkgConfig` and `providers` (apt `zlib1g-dev`), and
  `scripts/linux-check.sh` runs the native check

## [0.8.1] - 2026-10-02

### Fixed
- **zlib buffers are used only while their pointers are valid.** `compressWithZlib` and
  `decompressWithZlib` stored a buffer's `baseAddress` into `z_stream` inside
  `withUnsafeMutableBufferPointer` and called `deflate`/`inflate` after the closure had
  returned — undefined behaviour that worked only because the arrays did not move. The
  zlib call now runs inside both closures, as `ZlibStream` already did. This path runs on
  every platform when a compression level is given, and is the only inflate path on Linux.
- `compressWithZlib` converts sizes with `Int(exactly:)` / `uInt(exactly:)` and calls
  `deflateEnd` on every exit.

### Added
- `ZlibPathTests`: the zlib inflate path, previously reached only on Linux, now runs on
  every platform — round trips at five size classes and every public level, agreement
  with the platform inflate, and both wrong-declared-size errors.

## [0.8.0] - 2026-10-02

Reading is now safe on untrusted input: no archive, gzip member, or zlib stream can trap
the process, and none can make the reader allocate beyond the caller's limits.

### Added
- `ZIPLimits`, a `Sendable` set of ceilings: `maxEntryUncompressedSize` (default 1 GiB),
  `maxTotalUncompressedSize` (default 4 GiB), and `maxEntryCount` (default 65,536). The
  sizes are `UInt64` so the defaults are expressible where `Int` is 32 bits (watchOS)
- `limits:` parameters, defaulting to `ZIPLimits.default`, on `ZIPReader.read(from:)` (both
  overloads), `readEntry(named:from:)` and `listEntries(in:)`; `limit:` parameters on
  `GzipMember.decompress(_:)`, `GzipMember.read(contentsOf:)` and `ZlibStream.inflate(_:)`.
  Existing calls compile unchanged
- `ZIPError.limitExceeded(_:value:maximum:)`, naming the limit crossed and both values
- watchOS 10 and visionOS 1 in `platforms:`, verified with `xcodebuild` for generic
  watchOS (arm64 and arm64_32) and visionOS

### Changed
- **Breaking for exhaustive `switch`es over `ZIPError`**: the new `limitExceeded` case
- Declared sizes are checked **before** allocation. A deflated entry declaring more than
  DEFLATE's maximum expansion (1032:1) of its compressed size, or a stored entry whose
  two sizes disagree, throws `.malformedHeader`. A size over the limits throws
  `.limitExceeded`. Previously a ~100-byte archive could make the reader allocate 4 GiB
- `GzipMember` checks its ISIZE trailer against the limit and against the payload before
  using it as a buffer size. Previously a 20-byte member could request 4 GiB
- `ZlibStream.inflate` stops one byte past its limit instead of inflating without bound
- `GzipMember` is now declared `Sendable`
- A test fixture's temp-directory containment check compares path components instead of a
  string prefix, ahead of the quality gate reporting a bare prefix as an error.

### Fixed
- ZIP64 sizes, offsets, and counts at or above 2^63 (2^31 on 32-bit watchOS), and 32-bit
  fields on 32-bit platforms, trapped in `Int(_:)`. They now throw `.malformedHeader`;
  offset-plus-length sums are overflow-checked and throw `.truncated`
- A ZIP64 locator pointing past `Int.max` trapped on `offset + 56`; it is now ignored as
  any other unusable locator is
- A central directory entry count was reserved before it was checked, so a ZIP64 count
  could request terabytes. The count is now limited, and must fit in the bytes present
- Reading a `Data` slice (non-zero `startIndex`) misread every offset; slices are now
  rebased before parsing
- README claimed Swift 6.0+; the manifest has always declared swift-tools-version 6.2


## [0.7.0] - 2026-09-19

### Changed
- **Breaking.** One error vocabulary for every container. `GzipMember.Failure` and
  `ZlibStream.Failure` are gone; `ZIPReader`, `ZIPWriter`, `GzipMember` and `ZlibStream`
  all throw `ZIPError`. Three enums had grown to fifteen cases that did not agree — two
  nested types both named `Failure`, `checksumMismatch` carrying a path in one and not
  the other, and "input ended early" spelled three ways. Seven cases now cover all of it.
  Which container failed is told by the call you made, not by the error
- `ZIPError.truncatedArchive` is now `.truncated`; `.deflateError(_:)` is now
  `.decompressionFailed(_:)`
- `ZIPError.checksumMismatch` takes `path: String?`. A gzip member has a checksum but no
  path to attach it to, and optional is more honest than an empty string
- Unified deliberately before 1.0, which freezes the vocabulary. Doing it after would
  cost a major version

### Added
- Apache 2.0 license and NOTICE, making the package usable by the public it is published
  to (shipped in 3780269, unreleased until now)

### Fixed
- README advertised a ZIP64 threshold of 65,534 entries; the format's limit is 65,535

## [0.6.0] - 2026-08-25

### Added
- `ZlibStream` reads zlib-wrapped DEFLATE (RFC 1950) — the third container over the same
  engine, alongside raw deflate for ZIP entries and RFC 1952 for gzip
- Inflates streams whose output size is **unknown**, growing the buffer as needed.
  `Deflate` cannot serve this case: a ZIP entry's central directory declares its
  uncompressed size, so that path takes the size as an argument, while a bare zlib stream
  declares nothing
- `ZlibStream.isZlib(_:)` validates both header bytes, including the multiple-of-31 rule
  that distinguishes a real header from two bytes that merely start with `0x78`
- Corruption is detected via zlib's Adler-32 and reported, never returned
- `GzipMember` reads standalone gzip members (RFC 1952) -- a different container from
  ZIP, built from the pieces already here: the existing `Deflate` decoder unwrapped by
  a gzip header and trailer, with `CRC32` verifying the result
- Variable-length header parsing (FEXTRA, FNAME, FCOMMENT, FHCRC). A fixed 10-byte
  header decodes a `gzip -n` file correctly and silently corrupts a plain `gzip` one,
  so both variants are covered by committed fixtures
- Corruption is detected via the trailing CRC-32 and reported, never returned
- `GzipMember.read(contentsOf:)` accepts compressed and plain files alike, so callers
  that may receive either need not branch
- `GzipMember.isGzip(_:)` for magic-number detection
- DocC catalogue (`SwiftZIP.docc`) -- the package had none

### Fixed
- Documentation described an API that does not exist: an instance `ZIPReader(data:)`
  with `.entries` and `.extract(_:)`. The real type is a caseless enum of static
  methods returning `[ZIPEntry]`. Caught by the gate's doc-code checker, which
  compiles documentation fences
- Doc examples on `ZIPReader` and `ZIPWriter` did not compile: they referenced
  undefined `fileURL`, `archiveData`, and `data`, and `ZIPReader`'s fence declared
  `let entries` twice in one scope
- The DocC article did not run. It opened with `let archiveData = Data()` and read it
  — an empty `Data` is a *truncated* archive, not an empty one, so the article trapped
  on `ZIPError.truncatedArchive`. Its gzip example also read a `/tmp` path that need
  not exist. Both now build the input they consume

### Changed
- Test fixtures for gzip are committed rather than generated by spawning `/usr/bin/gzip`
  during the run. The spawn was an unbounded child process in the suite, and made
  results depend on whichever gzip the host shipped
- `.docc` catalogue and test fixtures are declared as target resources, so SwiftPM no
  longer reports unhandled files
- `.quality-gate.yml` sets `enabledCheckers: [all]`. Five checkers, `doc-run` and
  `doc-comment-code` among them, sit outside the default selection, which is why the
  broken examples above went unnoticed until this release

### Notes
- 144 tests, quality gate 0 errors / 0 warnings across 45 of 45 checkers
- **Version jumps 0.3.0 -> 0.6.0.** A `0.5.0` tag existed once and was lost when the
  guidelines-layout refactor rewrote history; the commit it named is gone. Reissuing
  0.5.0 on different content, or releasing a 0.4.0 that sorts below it, would both keep
  that ambiguity alive. 0.6.0 is unambiguously past the gap. `0.4.0` and `0.5.0` are
  retired and will not be published
- Verified against a real 313 MB `.gz`: 620,455,926 bytes, 127,029 records
- `GzipMember` reads the first member of a stream; concatenated multi-member gzip is
  not yet handled, which covers every file in use

## [0.3.0] - 2026-06-02

### Added
- Compression levels (`CompressionLevel`: fastest/fast/normal/best) via zlib
- Apple Compression framework remains the default when no level is specified
- zlib backend for explicit level control (system library, zero vendored code)
- zlib-based decompression fallback for non-Apple platforms
- Directory entry support with `ZIPEntry.directory()` factory and `isDirectory` property
- Unix file permissions in external attributes (`unixPermissions` property)
- Extended timestamps via Universal Time extra field (tag 0x5455, 1-second precision)
- Reader prefers UT timestamps over DOS timestamps when available
- Writer sets Unix platform (3) in version-made-by field
- Default permissions: `0o644` for files, `0o755` for directories
- 16 new tests (125 total) covering compression levels, directories, permissions, and extended timestamps

## [0.2.0] - 2026-06-02

### Added
- Writer Deflate compression with automatic fallback to stored when compression doesn't reduce size
- MS-DOS timestamp encoding/decoding (`DOSTime`) for entry modification dates
- ZIP64 extensions for archives exceeding 65,534 entries or 4GB sizes
- `ZIPEntry.modificationDate` property for reading and writing timestamps
- ZIP64 EOCD record, locator, and extra field support in both reader and writer
- 21 new tests (109 total) covering deflate writing, timestamps, and ZIP64

### Changed
- `ZIPEntry` initializer now accepts optional `modificationDate` parameter
- Writer uses `UInt64` internally for size/offset tracking
- Reader parses ZIP64 EOCD locator and extra fields for large archives

## [0.1.0] - 2026-06-02

### Added
- Pure-Swift ZIP archive reader and writer with zero external dependencies
- CRC-32 calculation with lookup table verification
- Deflate decompression via Apple Compression framework
- Deflate compression support (internal, preparing for writer integration)
- ZIPEntry, ZIPWriter, ZIPReader, ZIPError public API
- Support for stored and deflated entries on read
- Unicode path support (accented, CJK, emoji)
- 88 tests covering round-trip, real-world OOXML, edge cases
- Swift 6 strict concurrency compliance (all types Sendable)

[Unreleased]: https://github.com/jpurnell/SwiftZIP/compare/1.1.1...HEAD
[1.1.1]: https://github.com/jpurnell/SwiftZIP/compare/1.1.0...1.1.1
[1.1.0]: https://github.com/jpurnell/SwiftZIP/compare/1.0.0...1.1.0
[1.0.0]: https://github.com/jpurnell/SwiftZIP/compare/0.9.0...1.0.0
[0.9.0]: https://github.com/jpurnell/SwiftZIP/compare/0.8.1...0.9.0
[0.8.1]: https://github.com/jpurnell/SwiftZIP/compare/0.8.0...0.8.1
[0.8.0]: https://github.com/jpurnell/SwiftZIP/compare/0.7.0...0.8.0
[0.7.0]: https://github.com/jpurnell/SwiftZIP/compare/0.6.0...0.7.0
[0.6.0]: https://github.com/jpurnell/SwiftZIP/compare/0.3.0...0.6.0
[0.3.0]: https://github.com/jpurnell/SwiftZIP/releases/tag/0.3.0
[0.2.0]: https://github.com/jpurnell/SwiftZIP/commit/ccf81a3
[0.1.0]: https://github.com/jpurnell/SwiftZIP/commit/1c6209e

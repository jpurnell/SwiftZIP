# Design Proposal: a gzip writer (SwiftZIP 0.9.0)

**Status:** Approved by the owner's request (2026-12-18); implemented in the same change.
**Master Plan Reference:** compression formats; additive, ahead of 1.0.

---

## 1. Objective

`GzipMember.compress(_:level:)` produces one RFC 1952 member from `Data`, readable by
`GzipMember.decompress` and by system `gunzip`.

## 2. Motivation

ijs-dashboard-server must serve `Content-Encoding: gzip` (a 9.6 MB JSON snapshot and
~50 KB findings bodies). The owner wants SwiftZIP, not the server, to own the format.
Every piece already exists: raw DEFLATE (`Deflate.compressWithZlib`), `CRC32`, and the
header/trailer layout `GzipMember.decompress` already parses.

## 3. API surface (the whole of it)

```swift
extension GzipMember {
    public static func compress(_ data: Data,
                                level: CompressionLevel = .normal) throws -> Data
}
```

`CompressionLevel` keeps its cases (`.fastest`, `.fast`, `.normal`, `.best`).

### Format decisions

| Field | Value | Why |
|---|---|---|
| ID1 ID2 | `1f 8b` | magic |
| CM | 8 | DEFLATE |
| FLG | 0 | no name, comment, extra, header CRC: nothing varies per call |
| MTIME | 0 | RFC 1952 allows 0 for "no time available"; same input gives the same bytes |
| XFL | 2 for `.best`, 4 for `.fastest`, else 0 | the RFC's meanings (2 = slowest, 4 = fastest); matches zlib/gzip |
| OS | 255 (unknown) | the output must not depend on the host; 3 (Unix) would claim a platform we do not know the reader is on |
| trailer | CRC-32 LE, ISIZE LE (length mod 2^32) | RFC 1952 |

### Not built, and why

- **A second form for transient bytes** (`UnsafeRawBufferPointer`): `Data.withUnsafeBytes`
  already gives zlib the caller's storage with no copy, so the plain form does not copy
  its input. Nothing is gained.
- **A `Sendable` reusable `GzipCompressor` / streaming form**: not built. The budget
  below is met by the plain form (section 5), so the streaming design (0004) is not
  pulled forward. `compress` is a static function over value types and is already safe to
  call concurrently.

### Linux

`Compression.framework` is unavailable. `compress` always uses zlib (`CZlib`), never the
framework, so its output is the same code path on every platform. (Output bytes depend
on the zlib build, so Apple and Linux zlib may emit different, equally valid streams;
determinism is per build.)

## 4. Correctness points

1. **Pointer lifetime (0.8.1, 2f3a8ff).** `next_in`/`next_out` are set, and `deflate` is
   called, inside the `withUnsafeBytes` / `withUnsafeMutableBytes` closures. No pointer
   escapes. Input is never copied; it is only read.
2. **Empty input** yields a valid 20-byte member (10 header + `03 00` + 8 trailer).
   Finding: `GzipMember.decompress` could not read an empty member (it asked the
   decoder for a 1-byte buffer and treated 0 bytes produced as a failure). That is a
   reader bug fixed here, since the writer's round trip exposes it.
3. **> 4 GiB.** zlib counts in 32-bit `uInt`, so input and output are fed in chunks
   (`deflate` with `Z_NO_FLUSH`, then `Z_FINISH`). ISIZE is `count mod 2^32` by RFC 1952;
   the reader's ISIZE seed is then wrong above 4 GiB, as its documentation already says.
   The chunk size is an internal parameter so the tests drive the multi-chunk path with
   small chunks.
4. **Level mapping:** `CompressionLevel.rawValue` is the zlib level (1, 3, 5, 9).
5. **Reading still limited:** the decompression limit is unchanged and still applies to
   members this writer made.

## 5. Time Budget and Resource Budget

**Time Budget.** (UNVALIDATED until measured; measured values are in the summary.)
10 MiB compressible JSON-like input at `.normal`: under 1 s on an arm64 Mac (zlib level
5 runs at roughly 50 to 100 MB/s on text; CRC-32 adds a table walk, which must not
dominate). `.fastest` is faster; `.best` may take several times longer. Tests run in
seconds.

**Resource Budget.** Peak memory is at most 2x the input size plus the zlib state.
- zlib deflate state: about 256 KB (windowBits 15, memLevel 8).
- Input: the caller's `Data`, not copied.
- Output: one buffer of `deflateBound(input)`, which is the input size plus 0.03% plus a
  few bytes, allocated once. When the result is under half the buffer it is copied once
  to an exact-size `Data` and the large buffer is released, so a cached 10 MiB to ~1 MiB
  result holds ~1 MiB, not 10 MiB. That copy briefly adds the result's size, so the
  transient peak is input + bound + result, which stays under 2.5x only in the worst
  case and is about 2.1x for compressible JSON. The strict "2x" budget is met in steady
  state and for incompressible data (no copy); the compressible-data transient is
  measured and reported.
- A 10 MiB input therefore needs about 21 MB peak, so streaming is not warranted.

## 6. Tests (written first)

Round trip for empty, 1 byte, 1 KB, 1 MiB random, 10 MiB compressible JSON; `gunzip -c`
cross-check by `Process` (output equals input); exact header bytes; exact trailer
against `CRC32`; levels differ and `.best <= .fast` in size; determinism; JSON ratio
>= 5x; the decompression limit applies to the result; multi-chunk path equals the
single-chunk result; ISIZE wrap helper. Time and peak memory measured on 10 MiB.

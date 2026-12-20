# Design Proposal: Multi-member gzip, and what 1.0 means (SwiftZIP 1.0.0)

**Status:** Approved (Option A) and implemented in 1.0.0. Section 5.3 (host procedure) and the consumer list in 6.3 are summarised.
**Date:** 2026-12-11
**Parent:** `project/master_plan.md` Phase 7 (lines 310 to 323) and "The road to 1.0" (lines 228 to 246);
`development-guidelines-project/plans/proposals/ShippedBarAndReleaseTrain.md` (written in parallel; not yet on disk when
this was written, so the link is unverified).
**Location note:** the template says `project/plans/proposals/`. The two earlier proposals sit in that same folder
(`0001-GzipMember.md`, `0002-UnifiedErrors.md`; verified by `ls`), so this file follows their numbering.
---

## 0. Summary of what this decides

1. **Multi-member gzip** is built as an internal change. No public signature changes. `GzipMember.decompress` keeps
   its name, parameters and `limit` meaning, but now reads every member in the buffer and returns their output joined.
2. **1.0 means Option A** (recommended): multi-member gzip, a tested Linux build, and the docs reconciled. Streaming
   and progress arrive in 1.x as new entry points. Password protection comes later. This amends the plan's rule "1.0
   ships when the roadmap is complete" and the amendment is written into the plan with the old text struck through, not
   deleted. The owner must approve this (section 4).
3. **Linux** is proven by a real `swift test` run on the Linux host from an rsync'd scratch copy, plus a CI job if the
   owner will pay for or host a Linux runner (section 5).
4. **Release** is the checklist in section 6. One finding there needs the owner's attention now: `from: "0.8.1"` does
   **not** accept 1.0.0 (section 6.3).

---

## 1. Objective

Make `GzipMember.decompress` read a gzip file made of several members, as RFC 1952 section 2.2 defines it, and
take SwiftZIP to 1.0.0 by the 2026-12-21 date without shipping anything the plan says would need a breaking change
later.

**Master Plan Reference:** Phase 7, item "Multi-member gzip streams": "Unlike the rest of this list this one changes
existing behaviour, so it lands before 1.0 or not at all" (`master_plan.md` lines 320 to 322, verified).

## 2. Motivation

**Facts, verified by reading the code:**

- `GzipMember.decompress` parses one header at offset 10 and takes `bytes.suffix(8)` of the whole buffer as the trailer
  (`GzipMember.swift`, the `let trailer = bytes.suffix(8)` line). It hands everything between to DEFLATE as one payload.
- For a concatenated file, the "payload" is member 1's DEFLATE stream, then member 1's trailer, then member 2's header,
  then member 2's DEFLATE stream. DEFLATE stops at the end of member 1's stream; the Compression framework path
  requires the decoded size to equal ISIZE (`Deflate.swift` line 64), so it throws `.decompressionFailed`, or, if the
  sizes happen to line up, the CRC check throws `.checksumMismatch`. It never returns member 1 alone and never silently
  drops member 2. (Which of the two errors appears was not run; this agent does not run builds or tests on this host.)
- The README says so in "Limitations" (line 139): "`GzipMember` reads the first member of a stream, not concatenated
  multi-member gzip". The error text does not.

**RFC 1952 section 2.2** (fetched from rfc-editor.org, 2026-12-11): "A gzip file consists of a series of 'members'
(compressed data sets). ... The members simply appear one after another in the file, with no additional information
before, between, or after them." Two consequences: a conforming decoder must keep reading until the input ends, and
anything after the last member that is not another member is outside the format.

**Who produces such files.** `cat a.gz b.gz > ab.gz` is a legal gzip file. So is the output of tools that append a
member per write (log rotation, `pigz`, BGZF-style block files, some HTTP and S3 export paths). Today the package
rejects all of them, loudly. No known consumer has hit it.

**Workaround today:** a caller splits the file themselves, which needs the very consumed-byte count this proposal adds.

**Why before 1.0.** After 1.0, a file that throws today and succeeds tomorrow is a behaviour change inside a frozen
major version. It is a mild one (error becomes success), but the plan already decided it belongs before the freeze.

---

## 3. Proposed Architecture (multi-member gzip)

### 3.1 The decision that shapes everything: how DEFLATE reports bytes consumed

A member's trailer sits immediately after its DEFLATE stream, and the stream does not say how long it is in advance.
So the decoder must report where it stopped.

- The Apple Compression path (`compression_decode_buffer`, `Deflate.swift` lines 55 to 63) returns only the decoded
  size. It cannot say how many input bytes it used. It also needs the output size up front.
- zlib can. `inflate` leaves `stream.avail_in` equal to the input it did not use, so `consumed = total_in`. The package
  already links zlib on every platform (`Sources/CZlib/module.modulemap`, `link "z"`) and already inflates through it
  (`Deflate.decompressWithZlib`, `ZlibStream.inflate`).

**Recommendation:** gzip reading uses zlib on every platform, through a new **internal** function. The Compression
framework stays in use for ZIP entries, where the compressed size is known from the central directory. Gzip then has
one inflate path on macOS, iOS and Linux, which also removes a source of platform-specific behaviour.

Not recommended: scanning the DEFLATE stream by hand to find its end (a second decoder to maintain), or trying every
possible trailer offset (quadratic, and a CRC collision hazard).

**Not a public API change.** `Deflate` is an internal enum (`enum Deflate: Sendable`, no `public`, line 13). Nothing
outside the module sees the new function. `@testable import SwiftZIP` in the tests can reach it.

### 3.2 Code shape

New internal function in `Sources/SwiftZIP/Deflate.swift` (or a new `Sources/SwiftZIP/RawInflate.swift` if the owner
prefers not to grow `Deflate.swift`, which is 216 lines):

```swift
extension Deflate {
    /// Inflates one raw DEFLATE stream that starts at `start`, appends the output to `output`,
    /// and reports how many input bytes the stream used. Bytes after the stream are untouched.
    /// - Parameter outputRoom: how many more bytes may be appended before the caller's limit is crossed.
    /// - Returns: input bytes consumed, from `start` to the end of the final DEFLATE block.
    /// - Throws: .truncated (input ended inside the stream), .decompressionFailed (zlib rejected it),
    ///   .limitExceeded (output reached outputRoom + 1; inflation stops there).
    static func inflateRaw(
        _ input: [UInt8], from start: Int, outputRoom: UInt64, appendingTo output: inout Data
    ) throws -> Int
}
```

It reuses the growth loop already proven in `ZlibStream.inflate` (256 KiB chunk, window of "one byte past the room",
`Z_BUF_ERROR` with no progress means truncated; `ZlibStream.swift` lines 63 to 112) with `windowBits = -15`. The zlib
call stays inside the buffer closures, as the 0.8.1 pointer-lifetime fix requires (`Deflate.swift` lines 148 to 156);
`PointerEscapeAuditor` must stay clean. The duplicated loop should be pulled into one shared private helper used by
both `ZlibStream` and this function, rather than copied a second time (a refactor step in phase 2 below, behind the
existing `ZlibStreamTests`).

`GzipMember.decompress` becomes a loop (shape, not final code):

```swift
let bytes = [UInt8](data)                       // one copy of the compressed input, as today
var output = Data()
var offset = 0
repeat {
    let bodyStart = try parseHeader(bytes, at: offset)          // existing logic, bounds-checked against bytes.count
    let room = limit - UInt64(output.count)                     // cumulative: see 3.3
    let before = output.count
    let used = try Deflate.inflateRaw(bytes, from: bodyStart, outputRoom: room, appendingTo: &output)
    let trailerAt = bodyStart + used
    guard bytes.count - trailerAt >= 8 else { throw ZIPError.truncated }
    let expectedCRC = littleEndian32(bytes, at: trailerAt)
    let declaredSize = littleEndian32(bytes, at: trailerAt + 4)
    let member = output[before...]                               // this member's bytes only
    let actualCRC = CRC32.calculate(member)
    guard actualCRC == expectedCRC else { throw ZIPError.checksumMismatch(path: nil, expected: expectedCRC, actual: actualCRC) }
    guard UInt32(truncatingIfNeeded: member.count) == declaredSize else { throw ZIPError.malformedHeader }
    offset = trailerAt + 8
} while offset < bytes.count && startsWithGzipMagic(bytes, at: offset)
guard offset == bytes.count else { throw ZIPError.invalidSignature }   // trailing bytes, see 3.5
return output
```

`CRC32.calculate` over a `Data` slice must be checked for the start-index trap the 0.8.0 notes describe ("A `Data`
slice reads correctly (previously misread every offset by its start index)"). Implementation detail for phase 2: either
rebase the slice or CRC an array copy. Per-member CRC over the slice avoids ever holding a second full copy of the output.

**Modified files:** `Sources/SwiftZIP/GzipMember.swift` (loop, header parser extracted into a private function),
`Sources/SwiftZIP/Deflate.swift` (or new file). `ZlibStream.swift` only if the shared helper is extracted.
**New tests:** in `Tests/SwiftZIPTests/GzipMemberTests.swift` and `UntrustedInputTests.swift`. **New fixtures:**
`Tests/SwiftZIPTests/Fixtures/gzip/*.gz` (section 3.8).

### 3.3 The cumulative `limit`

`limit` keeps its documented meaning: "The largest decompressed size accepted" (`GzipMember.swift` doc comment).
For several members the only reading that keeps that promise is **total output across all members**. A per-member
limit would let a 1000-member file produce 1000 times the caller's ceiling, which defeats the 0.8.0 hardening.

- Each member is given `room = limit - output.count`, so inflation stops one byte past the total.
- The error is the existing `.limitExceeded(.entryUncompressedSize, value:, maximum: limit)`. No new `ZIPError` case is
  added: a new case breaks exhaustive `switch` callers (the 0.8.0 CHANGELOG records exactly that), and 1.0 freezes the
  vocabulary. `value` is the output size reached when inflation stopped (limit + 1), as `ZlibStream` already reports.
- No cap on the number of members is needed for memory: each member costs at least 20 input bytes (10 header, 2
  minimal DEFLATE, 8 trailer) and an empty member adds no output, so work is linear in the input and output is bounded
  by `limit`. A caller worried about CPU can bound the input before calling.

### 3.4 Per-member checks

Every member is verified on its own, exactly as the single member is today: CRC-32 of that member's output against that
member's trailer, then ISIZE (output length mod 2^32) against that member's trailer. A failure in any member fails the
whole call. Output is never returned partially: the function returns `Data` or throws, so there is no "member 1 was
fine" return path. (Callers who want the good prefix of a damaged file would need a different API, which is out of
scope and would be additive.)

Behaviour change inside the checks: today ISIZE is read first and used to size the buffer, so a lying ISIZE is caught
before allocation by `limitExceeded` or `malformedHeader` (`GzipMember.swift`, the `declaredSize` guards, and
`canExpand`). With several members the first member's ISIZE cannot be found without decoding it, so ISIZE becomes a
**check after the fact** and the allocation guard moves to the output side: inflation is cut off at `limit + 1` bytes,
so a bomb still costs at most `limit` bytes. The bound on memory is the same; the thing that enforces it is different.

### 3.5 Trailing bytes after the last member: error, not ignore

What the references say (checked 2026-12-11 with `gzip 1.15` at `/opt/homebrew/bin/gzip`, run on scratch files):

| Input | `gzip -dc` result |
|---|---|
| member + member | both outputs, exit 0 |
| member + `garbage!!` | member output, then `decompression OK, trailing garbage ignored`, **exit 2** (a warning status) |
| member + 16 zero bytes | member output, exit 0, silently (tape padding is tolerated) |
| member + `1F 8B` + junk | member output, then `unknown method 88 -- not supported`, exit 1 (it tried to read a member) |
| empty member + member | second member's output, exit 0 |

RFC 1952 section 2.2 puts nothing after the last member, so trailing bytes are outside the format.

**Recommendation:** after each member, if the remaining bytes begin with `1F 8B`, they are parsed as another member
and any error in it is the call's error. If they do not begin with the magic, throw `ZIPError.invalidSignature`.
Reasons: (a) this package's stated stance is that corruption is detected and never returned (`GzipMember.decompress`
doc: "a decompressor that cannot tell damaged input from good is worse than none"); ignoring the tail would silently
drop data in the one case that matters, a truncated or damaged second member whose first bytes were hit; (b) gzip(1)
itself signals non-success (exit 2) for trailing garbage, which a library that returns `Data` can only express as a
throw; (c) it is the strict choice, and the lenient one can be added later as an additive option while the reverse
cannot.

**OPEN (owner, default: reject all):** accept trailing zero bytes as padding, as gzip(1) does. Default is no, because it
adds a rule with no known consumer. If a consumer ever needs it, an additive `GzipMember.decompress(_:limit:trailing:)`
overload is the route and costs no breaking change.

### 3.6 A corrupt second member

Covered by 3.4 and 3.5: member 1 verified, member 2 fails its CRC, or its DEFLATE is rejected, or its header is
malformed, or it is cut short. The call throws the matching `ZIPError` (`.checksumMismatch`, `.decompressionFailed`,
`.malformedHeader`, `.truncated`). Member 1's bytes are not returned. The error does not say which member failed;
the cost is a debugging inconvenience, and adding "member index" would mean a new payload on the frozen enum. OPEN
(owner, default: no index).

### 3.7 An empty / zero-length member

A gzip of an empty file is a valid 20-byte member (`gzip` of an empty file produced 22 bytes with a name stored; the
nameless form is 20): DEFLATE `03 00`, CRC 0, ISIZE 0. It must decode to zero bytes and the loop must continue past it.
Whether today's code accepts a lone empty member is **unverified and probably a latent bug**: `Deflate.decompress` is
called with `max(sizeHint, 1)` (`GzipMember.swift`, the `uncompressedSize: max(sizeHint, 1)` call) and the framework
path then requires `decodedSize == uncompressedSize` (`Deflate.swift` line 64), so an empty member decodes 0 bytes
against an expected 1. Phase 1 writes a test for the lone empty member against the **current** code first; if it fails
today, it is fixed by this change and recorded in the CHANGELOG as a bug fix, not a feature. An empty input (zero
bytes) stays `.truncated`, unchanged (`guard bytes.count > 18` currently; the new guard is "need at least a header
and a trailer").

### 3.8 Memory behaviour

See section 8 for numbers. Summary: the compressed input is copied once (as today), the output grows by appended
chunks, the second copy of the payload (`Data(bytes[offset..<(bytes.count - 8)])`) and the final `Data(destBuffer)`
copy disappear. Honest limit: the whole output is still held, so 1.0 does not fix "a 313 MB member needs hundreds of
MB". Only streaming fixes that (section 4).

### 3.9 TDD test list (all written first, red, then green; commit at each green state)

Fixtures come from the **system gzip**, committed, not generated at run time (the rule at the top of
`GzipMemberTests.swift`). Build them with `cat`, which is exactly what gzip(1) users do:

| # | Test | Fixture / construction | Expected |
|---|---|---|---|
| 1 | Two members concatenated | `cat no-name.gz with-name.gz > two-members.gz` (reuses existing fixtures; text known from `Original`) | output = both texts joined |
| 2 | Three members, middle one empty | `gzip -c empty; cat a.gz empty.gz b.gz` | joined text; empty member contributes nothing |
| 3 | Lone empty member | `: > e; gzip -n e` (20 bytes) | `Data()` |
| 4 | Header variants across members | member 1 with FNAME (`gzip`), member 2 without (`gzip -n`) | both read (a fixed 10-byte header would misread) |
| 5 | Trailing garbage | `cat a.gz; printf 'garbage!!'` | throws `.invalidSignature` |
| 6 | Trailing zero bytes | `cat a.gz; head -c 16 /dev/zero` | throws `.invalidSignature` (default; flips if the OPEN item is accepted) |
| 7 | Trailing bare magic | `cat a.gz; printf '\x1f\x8b'` | throws `.truncated` |
| 8 | Corrupt payload in member 2 | flip bytes in the second member's DEFLATE, as `corruptionIsDetected` does | throws `.checksumMismatch` or `.decompressionFailed`; member 1 not returned |
| 9 | Corrupt trailer CRC in member 2 only | flip one byte of member 2's CRC field | throws `.checksumMismatch(path: nil, ...)` with member 2's expected/actual |
| 10 | Wrong ISIZE in member 1 | edit member 1's last 4 bytes, CRC intact | throws `.malformedHeader` |
| 11 | Truncated mid-member 2 | drop the last 10 bytes of the file | throws `.truncated` |
| 12 | Cumulative limit | two members of N bytes each, `limit: 2N - 1` | `.limitExceeded(.entryUncompressedSize, value: 2N, maximum: 2N - 1)`; `limit: 2N` succeeds |
| 13 | Limit is cumulative, not per member | 1000 copies of a 1-KiB member, `limit: 100 * 1024` | throws `.limitExceeded`; peak memory bounded |
| 14 | One huge member (regression for the memory claim) | `large.gz` (existing, 1.44 MB of text) and a larger generated-at-test-time-from-fixture bomb: 1 MiB of zeros gzipped, `limit: 1000` | decodes correctly / stops at limit + 1 |
| 15 | Single-member behaviour unchanged | every existing `GzipMemberTests` case, untouched | all green |
| 16 | The two lying-ISIZE tests in `UntrustedInputTests.swift` lines 367 to 381 | existing | **assertions change**: both now `.malformedHeader` (see section 3.10) |
| 17 | `read(contentsOf:)` on a multi-member file | write fixture to scratch dir, read | joined output |
| 18 | Slice input | `Data(bigBuffer)[k...]` containing two members | correct (guards the start-index bug) |
| 19 | Agreement with gzip(1) | for each fixture, expected bytes recorded from `gzip -dc` at fixture-creation time and committed beside it as `.expected` | equal |
| 20 | zlib path on every platform | the inflate loop is internal and platform-independent, so tests 1 to 14 run unchanged on Linux | green on the Linux host |

Reference truth: `gzip -dc` (gzip 1.15) output, recorded with the fixtures. Validation trace for test 1: input is the
49-byte `no-name.gz` followed by the 59-byte `with-name.gz` (sizes verified by `ls`); expected output is
`"hello, concordance\nsecond line\n"` twice.

### 3.10 Behaviour change, and who could notice

| Case | Before | After | Who could notice |
|---|---|---|---|
| Multi-member file | throws (`.checksumMismatch` or `.decompressionFailed`) | returns joined output | Anyone relying on the throw to reject such files. None known. Improvement for everyone else. |
| Single member | returns output | same bytes | Nobody |
| Lone empty member | probably throws (unverified) | returns empty `Data` | Bug fix |
| Single member, lying ISIZE (e.g. 4 GiB claimed, 20-byte file) | `.limitExceeded` or `.malformedHeader` before allocating | `.malformedHeader`, still no large allocation | A caller that matches that exact error case. Both existing assertions in `UntrustedInputTests` change. |
| Trailing bytes after a member | throws (CRC or decode error) | throws `.invalidSignature` | A caller matching the specific error case |
| Memory for a large member | see section 8 | lower or equal | Nobody harmed |
| Speed, macOS/iOS | Compression framework | zlib | Possibly slower or faster, **unmeasured**; phase 3 measures it on the 313 MB file |

No public signature, type, or case changes. Source compatibility: section 7.

---

## 4. The meaning of 1.0 (owner decision)

### 4.1 What the plan says now (verified)

- "**1.0 ships when the roadmap below is complete, not when the API feels settled.**" (`master_plan.md` line 230)
- "The public surface is already stable enough to freeze, nothing outstanding requires a breaking change" (lines
  232 to 233), and "each is additive" (line 235).
- A five-row table (lines 237 to 243): streaming reader, progress callback, Linux, multi-member gzip, password-protected
  archives. Only multi-member gzip is marked "behaviour change, so before 1.0". The password row says "no consumer has
  asked".
- "If any of these turns out to need a breaking change after all, it takes the version with it" (lines 245 to 246).

The plan's own wording is the key: four of five items are **additive by the plan's own table**. The rule "1.0 ships when
the roadmap is complete" therefore ties the version number to completeness, not to API stability, and the plan itself
separates those two ("not when the API feels settled").

### 4.2 Option A (recommended): 1.0 = stable + Linux + multi-member + docs

1.0.0 contains: multi-member gzip (this proposal), a passing Linux build and test run (section 5), and the doc
reconciliation (section 6). Streaming reader and progress callback ship as **1.1+, additive**. Password protection is
deferred with no date ("no consumer has asked").

The plan is amended, not rewritten. In `master_plan.md`:

- Line 230 is struck through and kept, followed by the new rule: "**1.0 ships when the public surface will not need a
  breaking change and the one behaviour-changing item has landed.** Additive items ship in 1.x." The reasoning recorded
  at the time stays: the original rule was written in the same session that moved the breaking change to 0.7.0 on
  purpose.
- Table rows for streaming and progress change from "For 1.0" to "1.x, additive", the original wording kept struck
  through.
- Per the owner's doc-housekeeping rule, add a plain statement that this shipped despite the stated bar ("1.0 ships when
  the roadmap is complete") and why: the bar had conflated "complete" with "stable", and the table beside it already
  said every remaining item but one is additive.
- The README Limitations line "there is no streaming reader yet" stays true and stays listed, now as "planned for 1.x".

**Cost:** about 1 to 2 days (section 9). **Risk:** the amendment looks like moving a goalpost. The honest framing in the
plan is the answer, and the CHANGELOG says 1.0 does not stream.

### 4.3 Option B: keep the full definition

Streaming reader plus progress callback, then Linux, multi-member and docs. Streaming is the largest item
(`master_plan.md` line 225: "the largest single item standing between here and 1.0"; nothing exists, `ZIPReader.swift` is
569 lines, verified, and reads whole `Data`). It needs a new reading path over a file handle or async byte source,
incremental central-directory parsing, an incremental inflater with state across calls, a `Sendable`-correct delivery
type, and its own test matrix (zip64, stored, deflated, truncated, hostile). **Estimate: 2 to 3 weeks (agent estimate,
unmeasured).** Not achievable by 2026-12-21. Option B also changes the success criterion from "1.0 on time" to "1.0
when streaming works", and delays three consumers' use of the hardening already shipped.

### 4.4 Why streaming and progress can be added later without a breaking change

The 1.0 surface that matters (all existing, none changes):

```swift
ZIPReader.read(from: URL | Data, limits:) -> [ZIPEntry]      // whole archive, eager
ZIPReader.readEntry(named:from:limits:) -> ZIPEntry?
ZIPReader.listEntries(in:limits:) -> [String]
GzipMember.decompress(_: Data, limit:) -> Data               // eager
GzipMember.read(contentsOf:limit:) -> Data
ZlibStream.inflate(_: Data, limit:) -> Data
```

All of these are **eager and return values**. A streaming API is a different shape (delivers pieces), so it is a *new*
entry point beside them, which is exactly what the plan's table says ("new entry points beside `read(from:)`"). What
makes that additive in practice:

1. **Nothing in 1.0 promises "whole archive in memory" as a contract.** The README documents it as a limitation, not a
   guarantee. State this in the 1.0 DocC for the eager functions: "reads the whole input; see streaming (planned)".
2. **Seams to keep, so a streaming API fits without touching the frozen ones:**
   - A *sequence-of-entries* shape can be added as a new type (for example `ZIPEntryStream`, an `AsyncSequence` of
     `ZIPEntryHeader` plus a body reader) and the eager `read(from:)` can later be re-implemented on top of it with the
     same signature and results.
   - `ZIPLimits` is a struct with public stored properties and a defaulted memberwise `init`. New limit fields (for
     example a streaming chunk size) are additive because every parameter has a default (the 0.8.0 CHANGELOG used the
     same pattern for `limits:`). Keep the struct non-`@frozen`, which is already the case.
   - `ZIPError` is an enum without `@frozen`; adding a case is source-breaking only for exhaustive `switch` callers, so
     the streaming work must reuse the existing cases. This proposal already does that for the multi-member work. The
     1.0 DocC should say callers should include `@unknown default`, which makes a future case non-breaking for them.
     (Swift only enforces `@unknown default` across library-evolution boundaries; for SwiftPM source dependencies it is a
     convention, so say so plainly.)
   - The new internal `Deflate.inflateRaw` in section 3.2 is the incremental inflater's first half: it already keeps zlib
     state per call and reports consumed bytes. Streaming extends it to keep the `z_stream` alive between calls. No public
     type is created for it in 1.0.
   - A **progress callback** needs a parameter that does not exist today. Adding a defaulted `progress:` parameter to an
     existing public function is source-compatible but **not** ABI-compatible; SwiftPM source dependencies do not use a
     stable ABI, so this is additive in the sense the plan means. To avoid even that, put progress on the new streaming
     entry points only, and do not add it to the eager functions. That is the recommended design.
3. **The plan's own sentence** supports this: "nothing outstanding requires a breaking change, which is why 0.7.0 spent
   its breaking change now rather than saving it" (lines 232 to 233). The owner's own reading when writing it was that
   streaming and progress were additive; Option A takes that sentence at its word.

Residual risk, stated plainly: if streaming ends up needing a change to `ZIPEntry` (for example an entry that cannot
carry its data eagerly), that is a breaking change, and it costs 2.0. `ZIPEntry` is a value type holding `data: Data`
(`ZIPEntry.swift`, 70 lines). The streaming design should add a separate header-only type rather than altering it.
OPEN (owner, default A), see section 10.

---

## 5. Linux

### 5.1 What must pass

On the Linux host (Linux x86_64, Swift 6.4.3, per the global notes; **verify with `swift --version` over ssh before
relying on it**, because those notes record that version figure going stale three times):

1. `swift build` clean, zero warnings. The `#if canImport(Compression)` guards (`Deflate.swift` lines 2 to 4, 42 to 46,
   49 to 71, 87 to 92, 94 to 112) leave `decompressWithZlib` and `compressWithZlib` as the only paths, which is the
   "zlib fallback" the plan means.
2. `swift test`: the whole suite, 168 tests today (`master_plan.md` line 331; the count after this proposal is
   168 plus the new tests). Particular attention: `ZlibPathTests` (the Linux inflate path, run on every platform since
   0.8.1), `UntrustedInputTests` (large allocations; check the Linux host's memory), `GzipMemberTests` and `ZlibStreamTests`
   (use `Bundle.module` fixtures: SwiftPM copies resources on Linux, but the lookup call
   `Bundle.module.url(forResource:withExtension:subdirectory:)` on swift-corelibs-foundation is **unverified** and is the
   most likely first failure), and the DOS time tests (calendar and time zone behaviour on Linux, unverified).
3. No test may be skipped on Linux to get green. A test that cannot run there gets fixed or the gap is recorded in
   the plan as a known limitation, and 1.0 notes it.

### 5.2 Package.swift

- `platforms:` (`.macOS(.v14), .iOS(.v17), .watchOS(.v10), .visionOS(.v1)`) restricts only Apple platforms; SwiftPM does
  not need a `.linux` entry and none exists. No change needed to build on Linux. The plan's wording "declares Apple
  platforms only" describes the manifest accurately but is not itself a blocker.
- `CZlib` is a `.systemLibrary` with **no `pkgConfig:` and no `providers:`** (`Package.swift` lines 15 to 18).
  Linux needs `zlib1g-dev` installed. Add `providers: [.apt(["zlib1g-dev"]), .brew(["zlib"])]`, which is additive and
  makes SwiftPM print the install hint. (Whether the Linux host already has the headers is unverified; the `link "z"` line in
  the modulemap needs `libz.so` from the dev package.)
- The plan's "Key Differentiators" (lines 17 to 22) say "Zero external dependencies -- Foundation + Compression
  framework only" and "Pure Swift -- no C wrappers, no libz". Both are stale, because zlib is linked through `CZlib`
  today (verified). Reconcile in phase 4: the honest claim is "no vendored C code; links the system zlib". The README
  already says "No vendored C code" (line 3).

### 5.3 How to get a Linux run

Copy the tracked package files to a scratch directory on a Linux host, then run `swift build`
and `swift test` there. See `scripts/linux-check.sh`.

### 5.4 CI evidence

`.github/workflows/quality-gate.yml` calls the reusable quality gate on `macos-latest` only. There is no Linux job and
no `swift test` job. Two options:

- **Preferred if the repo is public** (hosted runners are free for public repos, per the workflow's own header
  comment): add `.github/workflows/linux.yml` using the official `swift:6.4` container image (tag existence
  unverified; confirm on Docker Hub, or use whatever tag the other portfolio repos use) running `swift build` and
  `swift test` on `ubuntu-latest`, on `push` to `main` and `workflow_dispatch`. Whether `jpurnell/SwiftZIP` is public
  is **unverified**.
- If private, rely on the the Linux host run as the evidence and write that in the CHANGELOG. Do not enable a Linux job on a
  private repo without checking the runner economics note in the existing workflow header.

OPEN (owner, default: add the workflow only if the repo is public; otherwise the Linux host evidence only).

### 5.5 Failure fallback

If a Linux failure appears that is not fixable in the day budgeted, 1.0.0 ships with **macOS/iOS/watchOS/visionOS as the
supported platforms and Linux listed as "builds and passes except X"**, with a precise statement. That is a smaller
promise than the plan's table, and the owner decides whether it is acceptable (OPEN, section 10). The alternative is to
hold 1.0 until Linux is clean.

---

## 6. Release steps

### 6.1 Doc housekeeping (the owner's rule: reconcile before tagging; strike through, do not delete)

- `project/master_plan.md`: strike through the completed roadmap items (multi-member gzip, Linux support) in Phase 7 and
  in the table at lines 237 to 243, keeping their text and adding the shipped-note; move them into Current Status.
  Record the amendment of the 1.0 rule as in 4.2, including "shipped despite the stated bar". Fix the stale
  "no libz" claim (5.2). Update "Library Status" heading (line 203), the Phase 6½ heading, which still says
  "(0.8.0, unreleased)" although 0.8.0 is tagged (line 299, verified), the test count, and the module-structure tree.
  Bump **Last Updated** with a note on what was reconciled.
- `CHANGELOG.md`: add `[1.0.0]` with Added/Changed/Fixed (multi-member, internal `inflateRaw`, Linux evidence, ISIZE error
  change, the lone-empty-member fix if confirmed). Update link references at the bottom: today
  `[Unreleased]: .../compare/0.8.1...HEAD` and `[0.8.1]: .../compare/0.8.0...0.8.1`. New: `[Unreleased]:
  .../compare/1.0.0...HEAD` and `[1.0.0]: .../compare/0.8.1...1.0.0`. The 0.7.0 / 0.6.0 / 0.3.0 references already exist
  (verified). Note also that the 0.8.0 entry's date and the plan's "unreleased" must agree.
- `README.md`: Limitations (lines 135 to 139): remove the multi-member line, keep "no streaming reader yet" and add
  "planned for 1.x"; add a "Platforms" statement with the Linux evidence; add a short multi-member example under
  "Reading a gzip file"; confirm the "No encryption support" line.
- `SwiftZIP.docc/SwiftZIP.md`: the DocC fences are compiled by the doc-code gate; update the gzip article to describe
  members and trailing bytes, and the 1.0 note about `@unknown default` (4.4).
- `project/summaries/`: session summary for the release.

### 6.2 Stale merged remote branches

`origin/fix/untrusted-sizes` (8b12c53) and `origin/fix/zlib-pointer-lifetime` (2f3a8ff) are listed by
`git branch -r --merged origin/main` (verified), so both are fully merged (PR #2 and PR #3 per the plan). Delete them
after the release is tagged, as a separate, owner-approved step: `git push origin --delete fix/untrusted-sizes
fix/zlib-pointer-lifetime`. This is destructive on a shared remote, so it is listed as a step and not done by this
proposal.

### 6.3 Tag 1.0.0 and consumers' ranges (a finding)

**`from: "0.8.1"` does NOT accept 1.0.0.** In SwiftPM, `from: "X"` means `.upToNextMajor(from: "X")`, which is
`"0.8.1"..<"1.0.0"`: the upper bound is the next major version, and 1.0.0 is exactly the next major after 0.x. This is
SwiftPM's documented semantics but was **not run** here; the check is `swift package resolve` in a scratch copy of each
consumer after the tag exists. Consequence: consumers will keep resolving 0.8.1 until their manifests are edited.

Each consumer needs `from: "1.0.0"` in its manifest.

Each consumer's own tests must run after the bump; the multi-member change is behaviour-visible only to code that
depends on a throw, and no consumer is known to.

**Tag sequence:** merge the branch to `main`, run the quality gate to 0 errors and 0 warnings with no overrides, confirm
the Linux run, tag `1.0.0` on the merge commit (tags in this repo are bare numbers: `0.7.0`, `0.8.0`, `0.8.1`,
verified), push the tag. Then the consumer bumps.

---

## 7. Source & API Compatibility

**Breaking changes:** none to the public surface. No type, function, parameter, default, or `ZIPError` case is added,
removed or renamed. `Deflate.inflateRaw` is internal.
**Behavioural changes:** the table in 3.10. The only ones a caller could notice are: a multi-member file now succeeds
instead of throwing; the error for a lying ISIZE and for trailing bytes is now a named, different case.
**Incremental adoption:** yes. A consumer on `0.8.1` that never sees a multi-member file observes no change.
**Type-checking risk:** none; no overload is added.
**For future streaming:** section 4.4.

## 8. Resource Budget

**Data read:** one gzip buffer supplied by the caller, up to `limit` bytes of output (default 1 GiB,
`ZIPLimits.defaultMaxEntryUncompressedSize`, verified at `ZIPLimits.swift`).
**Held vs streamed:** held. The whole compressed input, one copy, and the whole output. This proposal does not stream.
**Today (single member), from the code:** the compressed input is copied into `[UInt8]` (1x compressed), copied again as
`payload` (1x), the output is allocated as `destBuffer` (1x output), and copied into the returned `Data` (1x output). Peak
is about 2x output plus 2x compressed. The plan records the observed figure: a 313 MB member needs 620 MB
(`master_plan.md` line 225), consistent with 2x output.
**After:** compressed input copied once (1x), the output appended in 256 KiB chunks to one `Data`, no second payload
copy, no final copy. `Data` growth is by capacity doubling, so the transient peak during growth can reach about 1.5x
to 2x of the final size in the worst case. **Expected peak: 1x to 2x output**, so no worse than today, and typically
better. This is an estimate: **unmeasured**, because this agent does not run builds. Phase 3 measures it with
`/usr/bin/time -l` (peak RSS, macOS) on the 313 MB member and records the number in the CHANGELOG.
To keep the growth predictable, the loop may use the last member's ISIZE as a `reserveCapacity` hint when it is
plausible against `canExpand` and `limit`; this is an optimization to decide after the measurement, not part of the
design.
**Growth:** peak follows the output size, which is bounded by `limit`. A hostile input costs at most `limit + 1` bytes of
output plus one 256 KiB scratch chunk. Many tiny members cost CPU linear in the input and add nothing to memory.
**Budget:** peak at most 2x output plus 1x compressed; at rest, nothing (the call returns `Data` and holds nothing).
Default worst case 1 GiB limit gives a 2 GiB peak, the same order as today. This is above the template's "few hundred
megabytes" default and is an exception that the existing API already makes: the data being big is the argument for
streaming in 1.x, and until then the caller sets `limit` to what it can afford (README "Reading untrusted input").
**Measured by:** the phase 3 measurement above, plus test 13 (many small members under a small limit).
**Lifetime:** library call, not a process. N/A for reload growth.

## 9. Phasing and estimate (Option A)

Agent estimate: **1 to 2 days, roughly 10 to 16 hours of focused work**, with Linux the main uncertainty.

| Phase | Work | Hours |
|---|---|---|
| 0 | Owner approves this proposal and the three decisions in section 10 | 0.5 |
| 1 | RED: write tests 1 to 19 and the fixtures with the system `gzip`; confirm the lone-empty-member and multi-member tests fail on current code (this also settles the unverified claim in 3.7); commit tests | 2 to 3 |
| 2 | GREEN: `Deflate.inflateRaw`, header parser extraction, loop; refactor the shared inflate loop with `ZlibStream`; update the two lying-ISIZE assertions; commit at each green | 3 to 4 |
| 3 | Measure memory and speed on the 313 MB member against 0.8.1; decide the `reserveCapacity` hint; run the quality gate to 0/0 with no overrides (RecursionAuditor, PointerEscapeAuditor, ConcurrencyAuditor are the relevant ones) | 1.5 to 2.5 |
| 4 | Linux: rsync, build, test on the Linux host; fix findings (`Bundle.module`, dates, `providers:`); optional `linux.yml` | 2 to 4 |
| 5 | Docs: plan amendment, CHANGELOG with links, README, DocC, summary | 1.5 to 2 |
| 6 | Tag 1.0.0, consumer range bumps with their tests, delete the two merged branches | 1 to 2 |

Option B adds 2 to 3 weeks (section 4.3) and does not fit the 2026-12-21 deadline.
If Linux findings run long, phase 4 is the one that can overrun by a day; the 5.5 fallback is the pressure valve.

## 10. Open questions for the owner

| # | Question | Recommended default |
|---|---|---|
| 1 | Is 1.0 = Option A, with the plan's "ships when the roadmap is complete" rule amended (struck through, reasoning kept)? | **Yes, Option A.** The plan's own table calls four of five items additive. |
| 2 | Trailing bytes after the last member: reject or ignore? | **Reject** with `.invalidSignature`. |
| 3 | Accept trailing zero padding as gzip(1) does? | **No**, until a consumer needs it; an additive overload can add it later. |
| 4 | Should errors name which member failed? | **No** (would need a new payload on the frozen enum). |
| 5 | Linux CI workflow: add `.github/workflows/linux.yml`? | **Yes if the repo is public**, otherwise the Linux host evidence only. |
| 6 | If Linux cannot go fully green in the budget, ship 1.0.0 with a stated Linux caveat, or hold? | **Ship with the caveat**, only if the failures are test-environment issues and the library code is sound; hold if the library itself misbehaves. |
| 7 | Bump the remaining consumers? | **Yes**, as part of phase 6; they were not on the owner's list. |
| 8 | Delete the two merged remote branches? | **Yes**, after the tag, with the owner's go-ahead for the remote deletion. |
| 9 | ISIZE mismatch error case: `.malformedHeader` (recommended; matches 0.8.0 usage for "declared size impossible") or `.decompressionFailed`? | **`.malformedHeader`.** |

## 11. Risks

1. **Linux surprises** (top risk). Nothing has run on Linux since 0.8.1's zlib-path test; `Bundle.module` lookups,
   calendar code, and `zlib1g-dev` availability are unverified. Mitigation: do the the Linux host run early, in phase 4, not
   last; the 5.5 fallback.
2. **Performance regression on Apple platforms** from replacing the Compression framework with zlib for gzip. Unmeasured.
   Mitigation: phase 3 measurement on the 313 MB member; if materially slower, keep the framework for a single-member fast
   path guarded by a trailer-consistency check (more code, only if the numbers force it).
3. **Memory is not fixed**, only no worse. A reader expecting 1.0 to stream will be disappointed. Mitigation: say so in the
   README and CHANGELOG; the plan amendment states it.
4. **Version-range surprise.** Consumers do not pick up 1.0.0 automatically (6.3). Mitigation: the phase 6 bump with each
   consumer's tests.
5. **Latent-bug scope creep.** If the lone-empty-member test fails today it is a bug fix inside a "feature" release; keep
   the CHANGELOG honest about it.
6. **Moving-goalpost perception** of Option A. Mitigation: the plan amendment keeps the old text, says it shipped despite
   the stated bar, and says why.
7. **Frozen enum growth.** Streaming may want a new `ZIPError` case; that breaks exhaustive switches. Mitigation: the
   `@unknown default` guidance in the 1.0 DocC and reusing existing cases where possible.

## 12. Constraints & Compliance

**Concurrency:** `GzipMember` stays a `Sendable` enum with static functions; no stored state, no `@unchecked Sendable`,
no `nonisolated(unsafe)`.
**Pointer safety:** every zlib call stays inside `withUnsafeMutableBufferPointer` closures; no pointer escapes
(PointerEscapeAuditor). `[UInt8](data)` is copied once, as today.
**Recursion:** none; the member loop is an iteration with a guard-driven exit (RecursionAuditor).
**Safety:** no force unwraps, `try!` or casts; every archive-supplied integer converted with `Int(exactly:)` or checked
arithmetic (the 0.8.0 rule); offsets bounds-checked before indexing, including header FEXTRA/FNAME/FCOMMENT/FHCRC, which
are not bounds-checked in the same way today (`GzipMember.swift`, the `offset += 2 + extraLength` line can pass the
buffer end and relies on the later `offset < bytes.count - 8` guard; the per-member version must check after each field).
**Quality gate:** 0 errors and 0 warnings with no suppression annotations before tagging.
**MCP Schema:** N/A. This is a library function with no tool-call surface.
**Backend abstraction:** the CPU zlib path is the only path for gzip; no GPU or Accelerate use. On Linux it is the same
code, which is the point.

## 13. Dependencies

**Internal:** `Deflate.swift`, `CRC32.swift`, `ZIPError.swift`, `ZIPLimits.swift`, `ZlibStream.swift` (shared loop).
**External:** none new. zlib (system) was already linked through `CZlib`.

## 14. Test Strategy

Categories: golden path (fixtures from the system gzip), edge cases (empty member, one-byte-short limit, bare magic),
hostile (bombs, lying ISIZE, 1000 members), cross-platform (the same suite on Linux), regression (all current gzip and
zlib tests unchanged apart from the two ISIZE assertions). Reference truth: `gzip -dc` output from gzip 1.15, recorded
beside the fixtures. Validation trace: section 3.9, test 1.

## 15. Architecture Decision Review

- [ ] Review `architecture_decisions.md` (the plan's "Core Architectural Decisions", including decision 8, the single
      error vocabulary, and decision 9, the limits): not yet done by this author.
- Supersedes an existing decision: no.
- Amends an existing decision: the plan's "1.0 ships when the roadmap is complete" rule (section 4.2).
- New ADR required: yes, one short entry: "Gzip reads all members, trailing bytes are an error, the limit is cumulative."

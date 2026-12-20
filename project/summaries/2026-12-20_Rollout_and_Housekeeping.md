# Session Summary: 1.0.0 and 1.1.0 rollout, and housekeeping

| Date | Phase | Status |
| :--- | :--- | :--- |
| 2026-12-20 | Phase 7 (1.0) and streaming (1.1) | COMPLETED |

## 1. Core Objective

Ship 1.0.0 (all non-streaming ZIP and gzip) and 1.1.0 (streaming), move consumers onto them,
and leave the project documents matching the code.

## 2. Design Decisions

- **Consumer libraries widen, apps require.** SwiftXLSX and SwiftITL accept `"<old>"..<"2.0.0"`,
  so that packages depending on them by path keep resolving. The two apps require `from: "1.1.0"`.
- **README examples are compiled.** `doc-code.includeReadme` is now on. The gate had only ever
  compiled the DocC catalogue. The key is `doc-code`; `docCode` is ignored with a warning.

## 3. Work Completed

- SwiftZIP 1.0.0 and 1.1.0 tagged and pushed. Details are in the two 2026-12-19 summaries.
- SwiftXLSX 0.37.4 and SwiftITL 1.0.0-beta.2 tagged and pushed (976 and 142 tests, gates passed).
- concordance and WineReference require SwiftZIP 1.1.0; pushed. Dependencies resolved, **not
  built or tested**, at the owner's request.
- README: all examples rewritten as compilable code; the illustrative marker removed.
- Local copies of all five repositories fast-forwarded.
- Shipped proposals moved to `project/plans/completed/`; master plan reconciled; the migration
  report moved to `project/summaries/archive/`.
- Build output cleared across the workspace with `quality-gate clean sweep`.
- Seven stale `// LIVE:` comments removed (228 tests and the gate passed).
- Follow-on work outside this repository (a tooling release and status updates) is recorded in
  those repositories. Nothing from it changes SwiftZIP.

## 4. Mandatory Quality Gate

`quality-gate --check all --no-cache`, 2026-12-20: **passed, 53 of 53 checkers**.
At the time, older `// LIVE:` comments suppressed six findings and acknowledged one; they were
removed afterwards and the gate passed again. Session closed 2026-12-20.

## 5. Project State Updates

- [x] Master plan updated
- No active checklist

## 6. Next Session Handover

### Immediate Starting Point

Nothing is in flight. `HANDOFF.md` (local, untracked) lists the optional follow-ups.

### Pending Tasks

- [x] ~~Fill the 1.1 test gaps, starting with writer cancellation~~ -- done 2026-12-20. They
  should have been in place before 1.1.0: the plan listed them. They found two cancellation
  bugs, and tightening the memory tests found a third: `ZIPFileSource` kept everything it read
  in memory on Apple platforms. All are fixed and released in 1.1.1. The 13 MB figure
  recorded for 1.1.0 did not cover reading through `ZIPFileSource`. 255 tests pass on macOS
  arm64 and Linux x86_64.
- [ ] Run the tests on aarch64 Linux (last done at 0.9.0)
- [x] ~~Decide on the `// LIVE:` comments~~ -- removed 2026-12-20; the checker passes without them
- [x] ~~Cut 1.1.1 for the memory and cancellation fixes and the README fix~~ -- tagged 2026-12-20

### Blockers

None.

### Context Loss Warning

GitHub Actions is disabled for this repository, so `.github/workflows/linux.yml` never runs.
`scripts/linux-check.sh` is the Linux check.

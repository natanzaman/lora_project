# Brief A2: P3-14 logs, two cap fixes in the recorder

Agent: `meshkit-implementer`, Sonnet, effort medium (two listed fixes, each with its test). Build folder `.build-impl-1`. Do not commit. Brief B (App) runs at the same time in `App/` only; do not touch `App/`.

## Read first
`docs/briefs/phase3-logs.md` (Storage and limits, Performance). Then `Sources/MeshKit/Diagnostics/DiagnosticLog.swift` and its tests in `Tests/MeshKitTests/Diagnostics/` (`DiagnosticLogTests.swift`, `DiagnosticTestSupport.swift`). The Diagnostics code is uncommitted work in the tree (`git status`).

## Files you may edit
`Sources/MeshKit/Diagnostics/DiagnosticLog.swift`, `Sources/MeshKit/Diagnostics/DiagnosticStore.swift` and `DiagnosticFiles.swift` (only if fix 2 needs a size query), `Tests/MeshKitTests/Diagnostics/DiagnosticLogTests.swift`, `Tests/MeshKitTests/Diagnostics/DiagnosticFileStoreTests.swift`. The public API must not change (the App is being written against it now); new internal or `config` fields with defaults are fine.

## Fixes (orchestrator decisions, 2026-10-12)
1. **A full snapshot keeps the error and what follows.** Today, once a snapshot holds 2000 events, later events and joined errors are not added, so the minute after the error can be lost. Instead, when the snapshot is at its cap, drop its oldest event from BEFORE the first trigger, so the trigger, every joined error and the events after them are kept. If no pre-trigger event is left, drop the oldest non-trigger event. Errors are never dropped while a non-error event remains. Test: 1990 pre-trigger events, an error, then 100 events and a second error inside the minute: the snapshot has 2000 events, both errors, and all 100 later events.
2. **The rolling log's 4 MB cap is a hard bound.** Today the newest segment is never removed, so one hour can grow past 4 MB (the benchmark wrote 8.8 MB). When the rolling log's total would pass the cap and only the current segment is left to delete, stop writing rolling lines until the next segment (the next UTC hour) and count each unwritten event in `DiagnosticCounters.dropped`. Snapshots keep working from memory. Record one `warning` event when this starts (at most once per segment) and make sure it does not loop. Test with a small cap set through `DiagnosticLogConfig`: the on-disk total never passes the cap, `dropped` counts the rest, writing resumes in the next hour, and a snapshot taken during the pause is complete.

## Done when
`swift build --build-tests --scratch-path .build-impl-1` with 0 warnings; `swift test --scratch-path .build-impl-1 --filter Diagnostic` passes; the benchmark (`MESHKIT_BENCH=1 swift test --scratch-path .build-impl-1 --filter DiagnosticBenchmark`) still runs, and you report its numbers. Report each fix, the files changed, and open questions.

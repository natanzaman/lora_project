# Phase 3 exit fixes E1: library (marks, executor, simulation)

Source: exit review of a44d624 (findings 2, 3, simulation trap, P3-6 divergence). Edit only the files named here and their tests. Do not commit. Run `tools/check.sh --quick` (or the targeted swift test filters) before handing back; report the exact result.

## 1. Corrupt / newer mark file must fail closed (review finding 2, major)
Today `FileNodeMarkStore.load` (Sources/MeshKit/NodeConfig/NodeMarkStore.swift) moves a corrupt file aside, throws `.corrupt` once, and the next load returns `[]`. A node that may hold an open transaction can then be compared and reported as configured.

Required behaviour:
- `FileNodeMarkStore`: while a quarantined `.corrupt` file exists and no `save` has succeeded since, every `load` throws `.corrupt` (not just the first). A file with a NEWER version is treated the same way (fail closed) but is NOT moved aside. A successful `save` clears the condition.
- `FileNodeMarkStore.save`: fsync the file (and use the same owner-only write approach `FileAppStateStore` uses; copy its helper rather than inventing a new one; P3-6 says extract a shared helper if that is a small change, otherwise leave the duplication and note it).
- `NodeConfigExecutor`: when the store load throws `NodeMarkStoreError.corrupt`, do NOT throw `writeFailed("mark store")`. Treat the marks as unknown: every node counts as "unconfirmed" until a confirmed discard. So `check` reports `transactionUnconfirmed` (it must not compare), and `apply` starts with the discard reboot, and after a confirmed discard clears the unknown state and saves the (now trustworthy) set. Other load errors (I/O) keep throwing as today.
- `FailureExplainer` (Sources/MeshKit/AppSupport/FailureExplainer.swift): add a case for `NodeMarkStoreError` (and the `writeFailed` step "mark store") with a plain explanation: the phone lost its record of whether the node was mid-change; restart the node, then set it up again. No values in the text.

Tests (add to the existing mark-store / executor test files):
- `ScriptedMarkStore` whose first load throws `.corrupt` and later loads return `[]`: a second `check` still reports `transactionUnconfirmed`; `apply` performs the discard reboot first; after it, a fresh check compares normally.
- `FileNodeMarkStore` with a corrupt file throws on two loads in a row; after a `save` loads return the saved set. Newer-version file: throws, file not moved, untouched until a save.
- Update `testCorruptFileIsMovedAsideAndReportedAsALoadError` (it pins "next load starts empty", which is now wrong).

## 2. In-flight save can make `persistOpenMark` skip the save that matters (finding 3)
In NodeConfigExecutor.swift (`saveMarks`, `saveMarksIfChanged`, `persistOpenMark`) `lastStored` is updated only when a save completes. Track `lastQueued` (the last set handed to the save chain) and compare against that in `saveMarksIfChanged`/`persistOpenMark`, or simply always save in `persistOpenMark`. Test: a mark store whose `save` waits on a gate; arm a restart-seen clear (queues `save({})`), then start an apply that opens a transaction, then release the gate; assert the saves end with `[..., [], [own]]` and that the `[own]` save completed before `begin_edit_settings` was handed over.

## 3. SimulatedNode trap (minor)
Sources/MeshKit/Simulation/SimulatedNode+Firmware.swift `protoPosition` (~377) crashes on |lat| or |lon| out of range or NaN. Validate/clamp in the public `moveFriend`, `setOwnPosition`, `Friend` entry points (clamp to valid range, NaN -> ignore/0). Add a test that an out-of-range or NaN position does not crash and is clamped.

## Out of scope
SimulatedNode unbounded `received/admin/settingIds` growth: do not change (logged as a P3 note by the orchestrator). App/ files are handled in E2.

Hand back: files changed, tests added, exact check result, anything you could not do.

# MeshKit (lora_project)

Standalone Swift package plus a disposable demo app that talks to Meshtastic LoRa nodes over BLE: off-grid crew location and text messaging. Built to move into `festy_app` later (do **not** modify `festy_app` from here). **`plan.md` is the roadmap; update its Progress log after every session.** `decisions.md` holds the key decisions, the Phase 2a spec decisions and the deferred findings; reviewers read it instead of `plan.md`.

## Layout
- `Sources/MeshProto/`: generated SwiftProtobuf code (Meshtastic protobufs plus `festy_mesh.proto`). Never hand-edit; run `tools/gen-proto.sh`. Generated files are committed.
- `Sources/MeshKit/`: UI-agnostic library (no SwiftUI). `Crew/` holds the crew key, QR payload, envelope crypto and replay window. `Transport/` (`MeshTransport` protocol, `StreamFramer`, `SerialTransport`, `MockTransport`, `RecordingTransport`; `BLE/`: `BLECentral`/`BLEPeripheral` seam, `CoreBluetoothCentral`, `BLETransport`), `Session/` (handshake, NodeDB, acks, reconnect), `Delivery/` (`DeliveryEngine`: queue, retry, receipts), `Location/` (node/phone sources and selector), `NodeConfig/` (`NodeConfigPlan`: pure crew-only plan and diff, spec section 13; `NodeConfigExecutor`: writes only what differs through `Session`, readback, SOS, connect guard).
- `Sources/meshctl/`: macOS CLI for desktop tests (`ports`, `ble-scan`, `nodes`, `send-text`, `watch`, `record`, `decode`, `channel-psk`, `channel-name`, `configure-node` (`--check-only`, `--ble-pin-file` required, development-only `--dev-keep-node-pin`), `sos`; node commands take `--port PATH` or `--ble auto|ID|NAME`). Its Info.plist (Bluetooth usage string) is linked into the binary from `Package.swift`. Pass the crew link with `--crew-file PATH|-`; `--crew` is development only and warns. Never point tests at a real `/dev/cu.*` port (use ptys) or real Bluetooth (use the fakes in `Tests/MeshKitTests/BLE/`); ask the user before any connection to a real device.
- `proto/meshtastic/`: git submodule pinned to Meshtastic protobufs `v2.7.26` (the stable firmware on the nodes; re-pinned from `v2.8.1` on 2026-10-07). `proto/festy_mesh.proto`: our schema.
- `spec/PROTOCOL.md` + `spec/vectors/*.json`: the over-the-air contract an Android client implements. **The spec is normative; fix the spec first, then the code.**
- `tools/ref_python/`: independent Python reference implementation and vector checker (venv in `.venv`, gitignored). `tools/vectors/generate.py` writes `spec/vectors/` from the spec.
- `App/` + `project.yml`: demo app (XcodeGen), added in Phase 3.

## Commands
- Full gate (run before every commit): `tools/check.sh` (zero-warning build incl. tests, `swift test` x3, iOS Simulator build, Python vectors + unit tests, secret scan, festy_app untouched; `CHECK_TEST_RUNS=N` for more runs)
- Build and test: `swift build`, `swift test`
- Regenerate MeshProto: `tools/gen-proto.sh` (needs `brew install protobuf swift-protobuf`)
- Python checker: `tools/ref_python/.venv/bin/python tools/ref_python/check_vectors.py` (run from the repo root); Python unit tests: `cd tools/ref_python && .venv/bin/python -m unittest discover -s tests -t .`
- Regenerate vectors (deterministic; independent of both implementations): `tools/ref_python/.venv/bin/python tools/vectors/generate.py`. Swift reads them from `spec/vectors/` (override with `MESHKIT_VECTOR_DIR`).
- Regenerate the demo Xcode project (Phase 3 on): `xcodegen generate`
- Token usage per agent and model from Claude Code's session logs (read-only, for comparing agent setups): `python3 tools/agent_usage.py` (`--last N`, `--since YYYY-MM-DD`, `--session ID`, `--total`, `--self-test`)
- Build folders (gitignored; never make up new names, each new one is a cold build of about 0.5 GB): `.build` (default), `.build-check` and `.build-xcode` (`tools/check.sh`), `.build-hw` (`configure-node.sh`), `.build-orch` (orchestrator), `.build-impl-1` to `.build-impl-3` (implementers), `.build-review` and `.build-cross-review` (reviewers), `.build-verify` (verifier).

## Conventions (mirrors festy_app)
- Short `///` comments that say *why*. Match the surrounding density and idiom.
- Public types are `Sendable`, and `Codable`/`Equatable` where sensible, with a memberwise `public init` and defaults.
- Timestamps are `Int64` ms since epoch; coordinates are WGS84 `lat`/`lng` doubles.
- Swift 5 language mode (tools-version 5.10; `SWIFT_VERSION: "5.0"` in the app). The only third-party dependency is SwiftProtobuf; ask before adding anything else.
- Never hand-edit the Xcode project; run `xcodegen generate`.
- Keep the contract platform-neutral: no wire behaviour may depend on an Apple API. Anything Android must replicate goes in `spec/`, with vectors.
- Code must not depend on a specific node model (T1000-E, T-Echo Plus, MeshTracker X1 ...).

## Working rules (every agent)
- A phase is done only when `tools/check.sh` passes and the app builds. Anything that needs a real phone, a real node or an outdoor test is logged as **UNVERIFIED**, never claimed.
- `spec/PROTOCOL.md` and `spec/vectors/` are the contract. If an implementation disagrees with the vectors, the spec was ambiguous: report it, do not "fix" the vector or the spec on your own.
- The Swift and Python implementations are written independently from the spec. Do not copy one from the other.
- Never hand-edit `Sources/MeshProto/` or the Xcode project (`tools/gen-proto.sh`, `xcodegen generate`).
- `Package.swift`, `proto/`, `spec/`, `plan.md`, `decisions.md`, shared protocols and git operations belong to the orchestrating agent; delegated agents edit only the files named in their brief.
- Do not modify `/Users/natanzamanzadeh/festy_app`. Ask the user before: `brew install`, any dependency beyond SwiftProtobuf, a new Python venv, editing CI or hooks, and opening any Bluetooth or serial connection to a real device. Tests never touch real Bluetooth or a real `/dev/cu.*` port.

## Orchestrating a session
- One phase per chat. When the checks and the exit review pass, update the Progress log and status table in `plan.md`, commit, then STOP. Do not start the next phase. The final message is ONE fenced markdown block, under about 80 lines, describing the final state only; write "unknown" rather than leaving a line out:
  ```
  # Handoff report: <phase name>
  - Commit(s): <hashes and one-line subjects>; branch; working tree clean? <yes/no>
  - Gate: tools/check.sh result (tests count and runs, warnings, iOS build, vectors, Python tests, secret scan, festy_app untouched)
  - What changed: <5 to 10 bullets, files or areas>
  - Decisions I made (that the user should know about): <bullets, each with the reason and how to reverse it>
  - Decisions needed from the user: <numbered, each with options and my recommendation>
  - Contradictions with docs/plan/spec: <what, where, which one I followed>
  - Exit review: <table: finding | severity | reviewer and model | verdict (confirmed / rejected with reason / needs decision) | fixed? (commit)>; include every rejected finding
  - Subagents: <for each: model it actually ran on, tokens it used (from its result), what it found (real vs noise), anything in its instructions that got in the way>
  - UNVERIFIED: <everything not run on real hardware or otherwise unproven>
  - Deferred findings added to decisions.md: <list>
  - Next chat: <one paragraph scope and preconditions>
  ```
- Context: a finished phase is not resumed. The next chat's kickoff is the handoff report. Compact this chat after implementation and before the exit review, so those turns are not re-reading the implementation tool log. Do not compact while a subagent is running.
- Delegate well-scoped work to subagents with self-contained briefs: goal, files to read (including the `spec/PROTOCOL.md` sections by number; agents read only those), the exact files they may create or edit, done-criteria, commands to run. Never let two subagents touch the same file. Subagents never change decisions; they report questions back. A review brief says to read each named file once and then report. A fix re-check brief is only the diff and the finding, and it says not to run tests and not to read `CLAUDE.md` or `decisions.md`.
- Do not trust "done": run the gate yourself before logging or committing: `git rev-parse --short HEAD` and `git status --short`, then `tools/check.sh` (in the background if it would block you; it prints a short summary and writes full logs to `.build-check/logs/`). If it fails, send `meshkit-verifier` to pull the failing tests and first errors out of the logs instead of reading them yourself. The last gate run must be on the tree you commit: if anything changed after it, run it again.
- Stage your new files with `git add <paths>` before the final gate: the secret scan reads git's index, so it does not see untracked files.
- Another chat may own files in the tree; the kickoff prompt names them. Commit only your own files with explicit `git add <paths>`, never `git add -A`.
- Spec changes: when a phase changes `spec/` or the wire format, run `meshkit-spec-adversary` once, right after the spec change and before any Swift or Python is written against it, and settle its findings (spec fixes, or decisions for the user) before implementation. It writes its case table and property checklist to its scratch folder and reports only the ambiguities, counts and paths: give the checklist path to `meshkit-implementer` to turn the properties into tests where practical, instead of reading it yourself. Do not rerun it at the end by default: `meshkit-python-reference` and the vectors catch later ambiguities. Rerun it, with a brief that names only the changed sections, only if a later change in the same phase is substantial (a new message type, or a change to encoding, crypto or check order).
- Exit review before committing a phase: run `meshkit-code-reviewer` on the code the phase added or changed, with effort `high`, or `xhigh` when the phase touched `Crew/` or the wire format. In Cursor, run `meshkit-cross-reviewer` in a new chat whose prompt is the diff and the same brief, and never pass one reviewer's findings to the other. Claude Code never launches it, including when a kickoff says to run the meshkit-* subagents. `meshkit-spec-adversary` is not part of the exit review (see Spec changes); list the checklist properties that were not turned into tests in the handoff report. Merge the findings, noting which reviewer raised each, and triage every finding (confirm, reject with reason, or needs user decision). Fixes go to `meshkit-implementer`, never to a reviewer and not to the orchestrator itself: brief it with the findings as the reviewers wrote them, the files it may change, and the suggested tests. Give all confirmed findings to one implementer; split them across parallel implementers only when they touch different files and the work is large. Fix confirmed contract-breaking, security and data-loss findings with a regression test; send anything that needs a spec change to the user. Fix confirmed bugs too, unless the fix is large or touches a decision; then record it under "Deferred findings" in `decisions.md` with the reason. After fixing a contract-breaking or security finding, send just the fix diff and the finding back to `meshkit-code-reviewer` (effort `high`) as a fix re-check before committing. After a reviewer finishes, check that `git status` is unchanged.

## Subagents
Defined in `.claude/agents/` and `.cursor/agents/` with the same names. Cursor prefers its own copy on a name clash, so in practice Claude Code uses `.claude/agents/` and Cursor uses `.cursor/agents/`. The two copies differ only in frontmatter: Cursor model IDs, which carry the effort in the ID (`claude-opus-5-5-high`), in one; Claude Code's `opus`/`sonnet`/`haiku` with a separate `effort:` field in the other. Edit both bodies together.
- `meshkit-implementer`: writes Swift code and tests from a brief, edits only the files the brief names, never commits, and reports open questions instead of deciding them. Give implementers that run in parallel separate build folders (`.build-impl-1/` to `.build-impl-3/`) in their briefs.
- `meshkit-verifier`: reads the logs of a failed gate run, or runs a long or partial check (soak runs), and reports verbatim, with the HEAD and `git status` it checked. Never edits. Passing gates are run by the orchestrator itself.
- `meshkit-code-reviewer`: reviews the paths in its brief without editing the repo; may run existing tests in `.build-review/` to confirm a finding. Numbered findings with severity, file and line, how each was confirmed, fix, and a test that would catch it; challenges to documented decisions listed separately.
- `meshkit-cross-reviewer`: the same review as `meshkit-code-reviewer` on a different model family, run independently of it; Cursor only by default; uses `.build-cross-review/` so both can run at once.
- `meshkit-spec-adversary`: reads only `spec/`, lists uncovered edge cases and ambiguities with proposed wording, writes proposed vectors to a scratch folder outside `spec/`, and writes a checklist of properties the spec requires. Runs before implementation, not in the exit review.
- `meshkit-python-reference`: extends `tools/ref_python/` from the spec alone, never reading `Sources/`, `Tests/` or the vector generator, and reports every ambiguity it resolved.

Briefs give scope and context (which paths, what changed, what to focus on). The agent files define the method, the severity scale (contract-breaking, security, data-loss, bug, minor) and the report format, so do not redefine those in a brief. Cursor's `readonly: true` blocks every shell command in a subagent, not only edits, so none of these use it.

Models:
- Run the orchestrator on Sonnet 5.5, high effort, for every phase; use Opus or Fable only if the user asks. Pick the model when the chat starts and do not switch mid-chat: switching re-sends the whole context without the cache.
- Opus is used only by `meshkit-code-reviewer`, `meshkit-spec-adversary`, and `meshkit-implementer` when it works on crypto in `Crew/`. No other subagent runs on Opus, including ones the orchestrator launches ad hoc: set their model explicitly rather than letting them inherit.
- Swift code is written by `meshkit-implementer`, which runs on Sonnet 5.5, high effort. Launch it without overriding its model, except with Opus for crypto in `Crew/`, and say so in the handoff report. If Sonnet fails the same fix twice, stop and list it in the handoff report as a decision for the user.
- Purely mechanical jobs use a fast model (Composer 2.5 Standard in Cursor, Haiku in Claude Code): regenerating files, running a script and reporting, and long polling, soak or hardware-wait loops.
- `meshkit-code-reviewer` runs on Opus 5.5, high effort; in Claude Code, launch it with effort `xhigh` when the phase touched `Crew/` or the wire format. In Cursor, `meshkit-cross-reviewer` and `meshkit-python-reference` run on GPT-5.3 Codex, so that one review and the reference implementation do not share the Swift author's model family. If a session's orchestrator and implementers run on a GPT model, run those two on a Claude model instead, and say so in the handoff report.
- The verifier runs on Composer 2.5 Standard in Cursor and Haiku in Claude Code.
- Opus 5.5 may hand security-flavoured requests to an older model without saying so. The handoff report's "model it actually ran on" line should catch this; if a reviewer ran on a different model from its file, say so.
- Claude Code never launches `meshkit-cross-reviewer`. After the phase, a new Cursor chat runs it over the diff, on a different model family from the code reviewer. While `.cursor/MODEL_RESTORE.md` is in effect, skip that run: the two reviewers are not on different families.

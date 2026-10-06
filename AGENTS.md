# MeshKit: instructions for coding agents

Read these, in order, before changing anything:

1. `CLAUDE.md`: layout, commands, conventions. It applies to every agent, not only Claude Code.
2. `plan.md`: the roadmap, decisions, build order and Progress log.
3. `spec/PROTOCOL.md` if you touch anything on the wire (crypto, QR, envelope, replay window).

## Rules that matter most
- One phase per session. End with a Progress log line in `plan.md` and a commit. Do not start the next phase.
- A phase is done only when `swift test` passes, the app builds, and its checks pass. Log anything you could not check (real phone, real node, outdoor test) as UNVERIFIED.
- `spec/PROTOCOL.md` and `spec/vectors/` are the contract. If an implementation disagrees with the vectors, the spec was ambiguous: report it, do not "fix" the vector or the spec on your own.
- The Swift and Python implementations are written independently from the spec. Do not copy one from the other.
- Never hand-edit `Sources/MeshProto/` or the Xcode project (`tools/gen-proto.sh`, `xcodegen generate`).
- `Package.swift`, `proto/`, `spec/`, `plan.md` and git operations belong to the orchestrating agent; delegated agents edit only the files named in their brief.
- Do not modify `/Users/natanzamanzadeh/festy_app`. No dependencies beyond SwiftProtobuf without asking; no `brew install` and no new Python venv without asking.

#!/bin/bash
# Regenerates Sources/MeshProto from proto/ (Meshtastic protobufs vendored as plain
# files at the version in proto/meshtastic/VERSION, plus proto/festy_mesh.proto). Needs: brew install protobuf swift-protobuf.
# Generated files are committed so a plain `swift build` works without protoc.
set -euo pipefail
cd "$(dirname "$0")/.."

OUT=Sources/MeshProto
rm -f "$OUT"/*.pb.swift
mkdir -p "$OUT"

# deviceonly*.proto are the node's internal flash layout (nanopb options); no client needs them.
MESHTASTIC=$(ls proto/meshtastic/meshtastic/*.proto | grep -v -e deviceonly)

protoc \
  -I proto/meshtastic -I proto \
  --swift_out="$OUT" \
  --swift_opt=Visibility=Public,FileNaming=PathToUnderscores \
  $MESHTASTIC proto/festy_mesh.proto

echo "Generated $(ls "$OUT"/*.pb.swift | wc -l | tr -d ' ') files into $OUT (protoc $(protoc --version | cut -d' ' -f2), protoc-gen-swift $(protoc-gen-swift --version | cut -d' ' -f2))"

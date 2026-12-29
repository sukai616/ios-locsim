#!/bin/bash
# 运行不依赖界面的纯逻辑单元测试
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT

xcrun swiftc -o "$OUT/refresh_gate_tests" \
  "$HERE/LocSim/RefreshGate.swift" \
  "$HERE/tests/RefreshGateTests.swift"
"$OUT/refresh_gate_tests"

xcrun swiftc -o "$OUT/coordinate_transform_tests" \
  "$HERE/LocSim/CoordinateTransform.swift" \
  "$HERE/tests/CoordinateTransformTests.swift"
"$OUT/coordinate_transform_tests"

xcrun swiftc -o "$OUT/status_parser_tests" \
  "$HERE/LocSim/Device.swift" \
  "$HERE/LocSim/StatusParser.swift" \
  "$HERE/tests/StatusParserTests.swift"
"$OUT/status_parser_tests"

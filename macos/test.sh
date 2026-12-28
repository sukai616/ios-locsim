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

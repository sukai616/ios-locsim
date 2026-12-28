#!/bin/bash
# 编译 Rust CLI 和 Swift 界面，打包成 LocSim.app
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(dirname "$HERE")"
APP="$HERE/LocSim.app"
GO_IOS="${GO_IOS_BIN:-$(go env GOPATH)/bin/go-ios}"
ARCH="$(uname -m)"

echo "==> 编译 Rust CLI"
cargo build --release --manifest-path "$ROOT/Cargo.toml"

echo "==> 编译 Swift 界面"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
xcrun swiftc -O -swift-version 5 -parse-as-library \
  -target "${ARCH}-apple-macos13.0" \
  -framework SwiftUI -framework AppKit -framework MapKit -framework CoreLocation \
  -o "$APP/Contents/MacOS/LocSim" \
  "$HERE"/LocSim/*.swift

cp "$HERE/Info.plist" "$APP/Contents/Info.plist"
cp "$HERE/LocSim.icns" "$APP/Contents/Resources/LocSim.icns"
cp "$ROOT/target/release/locsim" "$APP/Contents/Resources/locsim"
cp "$GO_IOS" "$APP/Contents/Resources/go-ios"
chmod +x "$APP/Contents/Resources/locsim" "$APP/Contents/Resources/go-ios"

echo "==> 临时签名"
codesign --force --deep --sign - "$APP"

echo "完成: $APP"

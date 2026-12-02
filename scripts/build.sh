#!/bin/bash
set -euo pipefail

project_dir="$(cd "$(dirname "$0")/.." && pwd)"
build_dir="$project_dir/build"
app_dir="$build_dir/HTTPPing.app"
architecture="$(uname -m)"

mkdir -p "$build_dir/module-cache" "$app_dir/Contents/MacOS"

swiftc \
  -swift-version 5 \
  -target "$architecture-apple-macos14.0" \
  -parse-as-library \
  -O \
  -framework SwiftUI \
  -module-cache-path "$build_dir/module-cache" \
  "$project_dir/Sources/HTTPPing.swift" \
  -o "$app_dir/Contents/MacOS/HTTPPing"

cp "$project_dir/App/Info.plist" "$app_dir/Contents/Info.plist"
codesign --force --sign - "$app_dir"
ditto -c -k --sequesterRsrc --keepParent \
  "$app_dir" "$build_dir/HTTPPing-macOS-$architecture.zip"

echo "Built $build_dir/HTTPPing-macOS-$architecture.zip"

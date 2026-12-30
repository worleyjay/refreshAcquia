#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
if [[ "$(uname -s)" != Darwin ]]; then
  echo "Run this builder on your Mac."
  exit 1
fi
if ! xcode-select -p >/dev/null 2>&1; then
  echo "Install the Apple Command Line Tools first:"
  echo "xcode-select --install"
  read -r -p "Press Return to close..." _
  exit 1
fi
app="$PWD/refreshAcquia.app"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
bundle="$tmp/refreshAcquia.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
cp Info.plist "$bundle/Contents/Info.plist"
cp Resources/engine.sh "$bundle/Contents/Resources/engine.sh"
arch="$(uname -m)"
xcrun --sdk macosx swiftc -swift-version 5 -parse-as-library -O \
  -target "$arch-apple-macosx13.0" -framework SwiftUI -framework AppKit \
  refreshAcquia.swift -o "$bundle/Contents/MacOS/refreshAcquia"
codesign --force --sign - "$bundle"
if [[ -e "$app" ]]; then
  echo "An application already exists: $app"
  echo "Move or delete that copy first, then run this builder again."
  read -r -p "Press Return to close..." _
  exit 1
fi
mv "$bundle" "$app"
echo "Created $app"
open "$app"
